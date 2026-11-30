SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c
# Remove a target whose recipe failed: a partial/empty output file would otherwise
# be seen as up-to-date on the next run and cascade empty data downstream
.DELETE_ON_ERROR:
.PHONY: default data download vocab fulltext annif config load train eval optimize compress decompress stats sankey

# Options
LOCALE          ?= en
# Cross-lingual vocab fallback (internal constant; set empty to disable):
# FALLBACK_LOCALE concepts without a $(LOCALE) document keep their foreign labels
# in the $(LOCALE) vocabulary and stay untrained.
FALLBACK_LOCALE := en
# Add paragraph-link QIDs to each document's subjects as bare Wikidata URIs —
# cross-subject gold labels for vocab concepts mentioned in the text. Off by
# default; concepts without $(LOCALE) sitelinks stay untrained.
LINK_SUBJECTS   ?= false
# Annif backend for core/class/occupation projects (internal constant)
BACKEND         := mllm
RUN_DATE        ?= $(shell date +%Y%m%d)
VOCAB_URI       := https://wikicore.ca/$(RUN_DATE)
# Union of locales to scan for sitelinks; sort dedupes when FALLBACK == LOCALE
space        := $(empty) $(empty)
SITE_LOCALES := $(if $(FALLBACK_LOCALE),$(subst $(space),|,$(sort $(FALLBACK_LOCALE) $(LOCALE))),$(LOCALE))

# Paths
ROOT_DIR   := $(PWD)
# Annif executable (internal constant; edit here if the Annif venv lives elsewhere)
ANNIF      := $(ROOT_DIR)/../Annif.nosync/.venv/bin/annif
SOURCE_DIR := $(ROOT_DIR)/source.nosync
WORK_DIR   := $(ROOT_DIR)/working.nosync
OUT_DIR    := $(ROOT_DIR)/wikicore-$(RUN_DATE)-$(LOCALE)

# Group source files
CLASS_FILES      := $(wildcard $(ROOT_DIR)/class/*.tsv)
OCCUPATION_FILES := $(wildcard $(ROOT_DIR)/occupation/*.tsv)

# Input dumps
# NB: a full Wikidata RDF dump (latest-all.nt.gz) is >1TB uncompressed; download it
# into $(SOURCE_DIR) manually or override the path (truthy BETA dumps contain NO
# Wikipedia sitelinks and yield an empty corpus), eg:
#   make data LOCALE=fr WIKIDATA_GZ=$(SOURCE_DIR)/wikidata-<date>-all.nt.gz
WIKIDATA_GZ ?= $(SOURCE_DIR)/latest-all.nt.gz

# Wikipedia dumps: new-style MediaWiki Content File Exports — one *directory* of
# standalone part XML files per wiki & date. Local-first: parts already in $(WIKIPEDIA_DIR)
# are verified by 'make download'; otherwise the newest export is recorded in $(EXPORT_STAMP).
WIKIPEDIA_HOST    := https://dumps.wikimedia.org
# Wikipedia wiki_id: <LOCALE>wiki (eg. frwiki); LOCALE stays separate from RUN_DATE
WIKIPEDIA_WIKI_ID := $(LOCALE)wiki
WIKIPEDIA_INDEX   := $(WIKIPEDIA_HOST)/other/mediawiki_content_current/$(WIKIPEDIA_WIKI_ID)
# NB: the wildcard also catches in-flight exports named <wiki_id>-<date>
WIKIPEDIA_DIR     := $(or $(firstword $(wildcard $(SOURCE_DIR)/$(LOCALE) $(SOURCE_DIR)/$(WIKIPEDIA_WIKI_ID)-*)),$(SOURCE_DIR)/$(LOCALE))
WIKIPEDIA_PARTS   := $(wildcard $(WIKIPEDIA_DIR)/*.xml.bz2)
WIKIPEDIA_STAMP   := $(WIKIPEDIA_DIR)/.complete
EXPORT_STAMP      := $(WIKIPEDIA_DIR)/.export-date
SHASUM            := $(shell command -v sha256sum || command -v shasum)
# Apple's sha256sum has no -a option; perl's shasum defaults to SHA-1, so it needs -a 256
SHASUM_OPT        := $(if $(findstring shasum,$(notdir $(SHASUM))),-a 256,)

# Python interpreter for wiki2jsonl.py, stats.py and sankey.py; wiki2jsonl.py needs
# the mwxml + wikitextparser packages. Prefer the project .venv (python3 -m venv .venv
# && .venv/bin/pip install mwxml wikitextparser); fall back to a python3 on PATH that
# has the packages, so a dep-less `python3` can't yield a silent empty corpus.
PYTHON := $(shell for p in .venv/bin/python $(HOME)/.pyenv/shims/python3 python3; do \
	command -v $$p >/dev/null 2>&1 || continue; \
	"$$p" -c 'import mwxml, wikitextparser' 2>/dev/null && { echo "$$p"; break; }; \
done)

# Extracted files
# Union sitelinks map: $(FALLBACK_LOCALE) + $(LOCALE), scanned in one dump pass;
# $1 = QID URI, $2 = sitelink URL (angle brackets preserved)
UNION_SITELINKS := $(WORK_DIR)/wikicore-sitelinks-union.tsv
SITELINKS_MAP   := $(WORK_DIR)/$(LOCALE)wiki_sitelinks.tsv
WIKIDATA_NT     := $(WORK_DIR)/$(LOCALE)wiki_wikidata.nt
WIKIPEDIA_TSV   := $(WORK_DIR)/$(LOCALE)wiki_corpus.tsv
WORK_CORPUS     := $(WORK_DIR)/$(LOCALE)wiki-parts
CORPUS_PARTS    := $(patsubst $(WIKIPEDIA_DIR)/%.xml.bz2,$(WORK_CORPUS)/%.tsv,$(WIKIPEDIA_PARTS))

# Concept URI lists generated from the class/occupation source files; real file
# prerequisites (not just directories) so parallel builds order correctly
CLASS_TSVS      := $(patsubst $(ROOT_DIR)/class/%.tsv,$(WORK_DIR)/class/%.tsv,$(CLASS_FILES))
OCCUPATION_TSVS := $(patsubst $(ROOT_DIR)/occupation/%.tsv,$(WORK_DIR)/occupation/%.tsv,$(OCCUPATION_FILES))

# SKOS files
SKOS_LABELS_NT := $(WORK_DIR)/wikicore-skos-labels-$(LOCALE).nt
# Foreign-language labels for uncovered concepts (FALLBACK_LOCALE etc.); matched
# against $(LOCALE) text via use_hidden_labels (the language tag is ignored)
FALLBACK_LABELS_NT := $(WORK_DIR)/wikicore-skos-labels-fallback-$(LOCALE).nt
PROPS_P31_NT  := $(WORK_DIR)/wikicore-P31.nt
PROPS_P106_NT := $(WORK_DIR)/wikicore-P106.nt
PROPS_P279_NT := $(WORK_DIR)/wikicore-P279.nt
PROPS_P361_NT := $(WORK_DIR)/wikicore-P361.nt
OUT_VOCAB     := $(OUT_DIR)/vocab

# JSONL fulltext files
WORK_FULLTEXT := $(WORK_DIR)/fulltext
OUT_FULLTEXT  := $(OUT_DIR)/fulltext

# Annif files
ANNIF_DATADIR  := $(OUT_DIR)/data
ANNIF_PROJECTS := $(OUT_DIR)/projects.d
ANNIF_VOCABS   := $(ANNIF_DATADIR)/vocabs
ANNIF_MODELS   := $(ANNIF_DATADIR)/projects
ANNIF_EVAL     := $(ANNIF_DATADIR)/eval
ANNIF_STAMP    := .trained
export ANNIF_DATADIR

# Uncovered vocabularies: one list per folder beside its own TSVs (core remainder
# in $(WORK_DIR), group lists in $(WORK_DIR)/class and $(WORK_DIR)/occupation),
# split into ~UNCOVERED_CHUNK_SIZE-line chunks (core-000, class-001, ...) with one
# SKOS vocab, project config and vocabulary id per chunk. Chunk count derives from
# the line count at parse time: run make again after a rebuild.
UNCOVERED_CHUNK_SIZE := 100000
UNCOVERED_LISTS := $(WORK_DIR)/uncovered.tsv $(WORK_DIR)/class/uncovered.tsv \
	$(WORK_DIR)/occupation/uncovered.tsv
UNCOVERED_CORE_LINES  := $(shell 2>/dev/null wc -l < $(WORK_DIR)/uncovered.tsv || echo 0)
UNCOVERED_CLASS_LINES := $(shell 2>/dev/null wc -l < $(WORK_DIR)/class/uncovered.tsv || echo 0)
UNCOVERED_OCC_LINES   := $(shell 2>/dev/null wc -l < $(WORK_DIR)/occupation/uncovered.tsv || echo 0)
UNCOVERED_CORE_STEMS  := $(shell awk 'BEGIN{for(i=0;i<$(UNCOVERED_CORE_LINES);i+=$(UNCOVERED_CHUNK_SIZE)) printf "%03d ", n++}')
UNCOVERED_CLASS_STEMS := $(shell awk 'BEGIN{for(i=0;i<$(UNCOVERED_CLASS_LINES);i+=$(UNCOVERED_CHUNK_SIZE)) printf "%03d ", n++}')
UNCOVERED_OCC_STEMS   := $(shell awk 'BEGIN{for(i=0;i<$(UNCOVERED_OCC_LINES);i+=$(UNCOVERED_CHUNK_SIZE)) printf "%03d ", n++}')
UNCOVERED_TSVS := $(addprefix $(WORK_DIR)/uncovered/core-,$(addsuffix .tsv,$(UNCOVERED_CORE_STEMS))) \
	$(addprefix $(WORK_DIR)/uncovered/class-,$(addsuffix .tsv,$(UNCOVERED_CLASS_STEMS))) \
	$(addprefix $(WORK_DIR)/uncovered/occupation-,$(addsuffix .tsv,$(UNCOVERED_OCC_STEMS)))
UNCOVERED_VOCABS := $(addprefix $(OUT_VOCAB)/uncovered/core-,$(addsuffix .nt,$(UNCOVERED_CORE_STEMS))) \
	$(addprefix $(OUT_VOCAB)/uncovered/class-,$(addsuffix .nt,$(UNCOVERED_CLASS_STEMS))) \
	$(addprefix $(OUT_VOCAB)/uncovered/occupation-,$(addsuffix .nt,$(UNCOVERED_OCC_STEMS)))
UNCOVERED_CFGS := $(addprefix $(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_uncovered_,$(addsuffix .cfg,$(basename $(notdir $(UNCOVERED_TSVS)))))
UNCOVERED_LOADED := $(addprefix $(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-uncovered-,$(addsuffix -$(LOCALE)/subjects.ttl,$(basename $(notdir $(UNCOVERED_TSVS)))))

# Per-group derived file lists (CLASS_*/OCCUPATION_* pairs share patterns)
CLASS_VOCABS    := $(patsubst $(ROOT_DIR)/class/%.tsv,$(OUT_VOCAB)/class/%.nt,$(CLASS_FILES))
OCCUPATION_VOCABS := $(patsubst $(ROOT_DIR)/occupation/%.tsv,$(OUT_VOCAB)/occupation/%.nt,$(OCCUPATION_FILES))
CLASS_CFGS      := $(patsubst $(ROOT_DIR)/class/%.tsv,$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_class_%.cfg,$(CLASS_FILES))
OCCUPATION_CFGS := $(patsubst $(ROOT_DIR)/occupation/%.tsv,$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.cfg,$(OCCUPATION_FILES))
CLASS_LOADED    := $(patsubst $(ROOT_DIR)/class/%.tsv,$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-class-%-$(LOCALE)/subjects.ttl,$(CLASS_FILES))
OCCUPATION_LOADED := $(patsubst $(ROOT_DIR)/occupation/%.tsv,$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-occupation-%-$(LOCALE)/subjects.ttl,$(OCCUPATION_FILES))
CLASS_MODELS    := $(patsubst $(ROOT_DIR)/class/%.tsv,$(ANNIF_MODELS)/wikicore_$(LOCALE)_$(BACKEND)_class_%/$(ANNIF_STAMP),$(CLASS_FILES))
OCCUPATION_MODELS := $(patsubst $(ROOT_DIR)/occupation/%.tsv,$(ANNIF_MODELS)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%/$(ANNIF_STAMP),$(OCCUPATION_FILES))
CLASS_JSONL     := $(patsubst $(ROOT_DIR)/class/%.tsv,$(WORK_FULLTEXT)/class/%.jsonl,$(CLASS_FILES))
OCCUPATION_JSONL := $(patsubst $(ROOT_DIR)/occupation/%.tsv,$(WORK_FULLTEXT)/occupation/%.jsonl,$(OCCUPATION_FILES))
# Split stamps live in a hidden .stamps/ dir so OUT_FULLTEXT holds only real artifacts
CLASS_STAMPS    := $(patsubst $(ROOT_DIR)/class/%.tsv,$(OUT_FULLTEXT)/.stamps/class/%.stamp,$(CLASS_FILES))
OCCUPATION_STAMPS := $(patsubst $(ROOT_DIR)/occupation/%.tsv,$(OUT_FULLTEXT)/.stamps/occupation/%.stamp,$(OCCUPATION_FILES))
CLASS_EVAL_JSON := $(patsubst $(ROOT_DIR)/class/%.tsv,$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_class_%.json,$(CLASS_FILES))
OCCUPATION_EVAL_JSON := $(patsubst $(ROOT_DIR)/occupation/%.tsv,$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.json,$(OCCUPATION_FILES))
CLASS_EVAL_TSV  := $(patsubst $(ROOT_DIR)/class/%.tsv,$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_class_%.tsv,$(CLASS_FILES))
OCCUPATION_EVAL_TSV := $(patsubst $(ROOT_DIR)/occupation/%.tsv,$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.tsv,$(OCCUPATION_FILES))

# Core & ensemble equivalents of the lists above
CORE_CFG     := $(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_core.cfg
ENSEMBLE_CLASS_CFG      := $(ANNIF_PROJECTS)/wikicore_$(LOCALE)_ensemble_class.cfg
ENSEMBLE_OCCUPATION_CFG := $(ANNIF_PROJECTS)/wikicore_$(LOCALE)_ensemble_occupation.cfg
ENSEMBLE_ALL_CFG        := $(ANNIF_PROJECTS)/wikicore_$(LOCALE)_ensemble_all.cfg
CORE_LOADED  := $(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-core-$(LOCALE)/subjects.ttl
ENSEMBLE_LOADED := $(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-class-$(LOCALE)/subjects.ttl \
	$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-occupation-$(LOCALE)/subjects.ttl \
	$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-all-$(LOCALE)/subjects.ttl
CORE_MODEL     := $(ANNIF_MODELS)/wikicore_$(LOCALE)_$(BACKEND)_core/$(ANNIF_STAMP)
CORE_EVAL_JSON := $(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_core.json
CORE_EVAL_TSV  := $(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_core.tsv
FULLTEXT_STAMPS := $(OUT_FULLTEXT)/.stamps/core.stamp $(CLASS_STAMPS) $(OCCUPATION_STAMPS)

# Default (help) target
default:
	@echo "-----------------"
	@echo "Wiki Core toolkit"
	@echo "-----------------"
	@echo "Usage: make [TARGET] [-j N] [OPTIONS]"
	@echo "	eg. make annif -j 4 LOCALE=fr"
	@echo ""
	@echo "Targets:"
	@echo "data"
	@echo "	vocab		Generate Wikidata SKOS vocabs (.nt)"
	@echo "	fulltext	Generate JSONL text splits (.jsonl)"
	@echo "	stats		Generate statistics (.tsv)"
	@echo "	sankey		Generate Sankey diagram data (.txt)"
	@echo ""
	@echo "annif"
	@echo "	config		Generate Annif project configs (.cfg)"
	@echo "	load		Load vocabs into Annif (incl. class/occupation/all)"
	@echo "	train		Train Annif projects"
	@echo "	optimize	Optimize Annif projects (.tsv)"
	@echo "	eval		Evaluate Annif projects (.json)"
	@echo ""
	@echo "download		Fetch the newest Wikipedia export (or verify local parts)"
	@echo "compress		Compress files for Github (.gz)"
	@echo "decompress		Extract files from Github"
	@echo ""
	@echo "Options:"
	@echo "	-j N		Number of parallel jobs ('-j' alone means all CPUs)"
	@echo "	RUN_DATE	Default '$(RUN_DATE)' (eg. YYYYMMDD)"
	@echo "	LOCALE		Default '$(LOCALE)'"
	@echo "	LINK_SUBJECTS	Default '$(LINK_SUBJECTS)' (paragraph links as gold URIs)"
	@echo ""

# Data targets (time: ~2h on M4/10)
data:	vocab fulltext stats sankey
	@echo "  LOCALE=$(LOCALE)"
	@echo "  RUN_DATE=$(RUN_DATE)"

vocab:	$(OUT_VOCAB)/core.nt $(UNCOVERED_VOCABS) $(CLASS_VOCABS) $(OCCUPATION_VOCABS)

fulltext: $(FULLTEXT_STAMPS)

stats:	$(OUT_DIR)/stats.tsv

sankey:	$(OUT_DIR)/sankey.txt

# Annif targets
annif:	config load train
	@echo "  LOCALE=$(LOCALE)"
	@echo "  RUN_DATE=$(RUN_DATE)"
	@echo "  BACKEND=$(BACKEND)"

config:	$(CORE_CFG) $(UNCOVERED_CFGS) $(CLASS_CFGS) $(OCCUPATION_CFGS) \
	$(ENSEMBLE_CLASS_CFG) $(ENSEMBLE_OCCUPATION_CFG) $(ENSEMBLE_ALL_CFG)

# NB: uncovered projects are never trained, one vocab per folder; the
# class/occupation/all vocabularies are cat-ed into working.nosync and loaded under
# the vocab ids the ensemble configs reference (parsing the 'all' union is RAM-heavy)
load:	$(CORE_LOADED) $(UNCOVERED_LOADED) $(CLASS_LOADED) $(OCCUPATION_LOADED) \
	$(ENSEMBLE_LOADED)

train:	$(CORE_MODEL) $(CLASS_MODELS) $(OCCUPATION_MODELS)

eval:	$(CORE_EVAL_JSON) $(CLASS_EVAL_JSON) $(OCCUPATION_EVAL_JSON)

optimize: $(CORE_EVAL_TSV) $(CLASS_EVAL_TSV) $(OCCUPATION_EVAL_TSV)

# Download & compress. Local-first: verified local parts are reused as-is;
# otherwise the newest export is fetched (no date guessing: the ~7-day publish
# lag could point at an unpublished one) and recorded in $(EXPORT_STAMP).

# Shell snippet: infer the export date from the first local part filename.
# NB: single $ so $(firstword ...) expands during $(call) expansion; $(call)
# output is not re-expanded by make
define export_date_from_parts
basename $(firstword $(WIKIPEDIA_PARTS)) | sed 's/^$(WIKIPEDIA_WIKI_ID)-//;s/-p[0-9]*p[0-9]*\.xml\.bz2$$//'
endef

# Verify downloaded parts against SHA256SUMS
define verify_parts
	cd $(WIKIPEDIA_DIR) && $(SHASUM) $(SHASUM_OPT) --check SHA256SUMS
endef
download:
	@if [ -f $(WIKIPEDIA_STAMP) ]; then \
		date=$$(cat $(EXPORT_STAMP) 2>/dev/null); \
		if [ -z "$$date" ] && [ -n "$(WIKIPEDIA_PARTS)" ]; then \
			date=$$($(call export_date_from_parts)); \
			if [ -n "$$date" ]; then \
				echo "$$date" > $(EXPORT_STAMP); \
				echo "  Export: already verified ($(WIKIPEDIA_STAMP) present); export date $$date (recorded in $(EXPORT_STAMP))"; \
			else \
				echo "  Export: already verified ($(WIKIPEDIA_STAMP) present); export date unknown (unparseable part names)"; \
			fi; \
		else \
			echo "  Export: already verified ($(WIKIPEDIA_STAMP) present); export date $${date:-unknown}; skipping"; \
		fi; \
	elif [ -n "$(WIKIPEDIA_PARTS)" ] && [ -f $(WIKIPEDIA_DIR)/SHA256SUMS ]; then \
		date=$$($(call export_date_from_parts)); \
		echo "  Export: using local parts from $$date (recorded in $(EXPORT_STAMP))"; \
		echo "$$date" > $(EXPORT_STAMP); \
		$(call verify_parts) && touch $(WIKIPEDIA_STAMP); \
	else \
		date=$$(wget -q -O - $(WIKIPEDIA_INDEX)/ | sed -n 's|.*href="\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)/".*|\1|p' | sort | tail -1); \
		[ -n "$$date" ] || { echo "  Export: no exports listed at $(WIKIPEDIA_INDEX)/" >&2; exit 1; }; \
		echo "  Export: $(WIKIPEDIA_WIKI_ID) $$date (newest available; recorded in $(EXPORT_STAMP))"; \
		echo "$$date" > $(EXPORT_STAMP); \
		mkdir -p $(WIKIPEDIA_DIR); \
		wget -q -O $(WIKIPEDIA_DIR)/SHA256SUMS $(WIKIPEDIA_INDEX)/$$date/xml/bzip2/SHA256SUMS; \
		cd $(WIKIPEDIA_DIR); \
		for part in $$(awk '{print $$NF}' SHA256SUMS); do wget -c -q $(WIKIPEDIA_INDEX)/$$date/xml/bzip2/$$part; done; \
		$(call verify_parts) && touch $(WIKIPEDIA_STAMP); \
	fi

compress: $(OUT_VOCAB) $(OUT_FULLTEXT)
	find $(OUT_VOCAB) $(OUT_FULLTEXT) -maxdepth 2 -type f \
		\( -name "*.nt" -o -name "*.jsonl" \) -exec pigz -k -f {} +

decompress:
	find $(OUT_DIR) -maxdepth 3 -type f -name "*.gz" -exec pigz -dk -f {} +

# 1. Extract URIs with Wikipedia sitelinks (10M unfiltered; 7.4M filtered): one scan
#    for the FALLBACK+LOCALE union (feeds step 2) plus the LOCALE-only map (step 3),
#    filtering structural statements. Time: 20 min on M4/10

# Content-stability guard: replace $@ only when the rebuilt content differs,
# preserving its mtime — content-identical rebuilds (eg. after an upstream
# re-run) don't cascade into the expensive corpus chain
define replace_if_changed
	if [ -f $@ ] && cmp -s $@.tmp $@; then rm -f $@.tmp; else mv -f $@.tmp $@; fi
endef
$(UNION_SITELINKS): $(WIKIDATA_GZ) | $(WORK_DIR)
	pigz -dc $< \
		| rg "($(SITE_LOCALES)).wikipedia.org.*?schema.org/about" \
		| rg -v 'wiki/(?:Category|Template|Portal|Wikipedia|Module):|List_of_.+' \
		| awk '{print $$3 "\t" $$1}' \
		> $@.tmp
	$(replace_if_changed)

# Sitelinks map: the $(LOCALE) slice of the union. The union's mtime can bump
# without changing this map (content-identical union rebuilds, partial cleanups);
# the $@.src side file short-circuits those rebuilds, and replace_if_changed
# keeps $@'s old mtime so the corpus chain stays quiet.
$(SITELINKS_MAP): $(UNION_SITELINKS)
	@if [ "$$(stat -f '%m:%z' $< 2>/dev/null || stat -c '%Y:%s' $< 2>/dev/null)" = "$$(cat $@.src 2>/dev/null)" ]; then \
		exit 0; \
	else \
		awk -F'\t' '$$2 ~ /^<https:\/\/$(LOCALE)\.wikipedia\.org\//' $< > $@.tmp; \
		if [ -f $@ ] && cmp -s $@.tmp $@; then rm -f $@.tmp; else mv -f $@.tmp $@; echo "  $(LOCALE) sitelinks map updated"; fi; \
		stat -f '%m:%z' $< 2>/dev/null > $@.src || stat -c '%Y:%s' $< > $@.src; \
	fi

# 2. Extract N-triples for subjects with a union sitelink (25M); keeps skos labels in
#    all site locales (foreign labels serve uncovered topics). Time: 23 min on M4/10
$(WIKIDATA_NT): $(WIKIDATA_GZ) | $(UNION_SITELINKS)
	pigz -dc $< \
		| rg -e '/prop/direct/(P31|P279|P361|P106)>|skos/core#.*"@($(SITE_LOCALES)|mul) \.' \
		| awk -v sf=$(UNION_SITELINKS) 'BEGIN{while((getline<sf)>0)sl[$$1]=1}{if($$1 in sl)print}' \
		> $@

# 3. Build TSV corpus for Wikipedia documents (~7.1M pages for en): process each
#    self-contained XML part in parallel, merge with one sorted pass (sort -u) and
#    dedupe by document URI. Time: 1h 30min on M4/10 for full enwiki
$(WORK_CORPUS)/%.tsv: $(WIKIPEDIA_DIR)/%.xml.bz2 $(SITELINKS_MAP) | $(WORK_CORPUS)
	@test -n "$(PYTHON)" || { echo "No python3 with mwxml + wikitextparser found; install them into a python3 on PATH (eg. pip install mwxml wikitextparser)" >&2; exit 1; }
	lbzip2 -dc $< | $(PYTHON) wiki2jsonl.py $(SITELINKS_MAP) $(LOCALE) $(WORK_CORPUS)/$*-unmapped.jsonl $(LINK_SUBJECTS) > $@.tmp
	mv -f $@.tmp $@

$(WIKIPEDIA_TSV): $(WIKIPEDIA_STAMP) $(CORPUS_PARTS)
	@test -n "$(CORPUS_PARTS)" \
		|| { echo "No $(LOCALE)wiki part files in $(WIKIPEDIA_DIR); run 'make download'" >&2; exit 1; }
	@for f in $(notdir $(CORPUS_PARTS)); do \
		rg -qF "$${f%.tsv}.xml.bz2" $(WIKIPEDIA_DIR)/SHA256SUMS \
			|| { echo "Stray part not in SHA256SUMS: $${f%.tsv}.xml.bz2" >&2; exit 1; }; \
	done
	cat $(CORPUS_PARTS) | LC_ALL=C sort -u | awk -F'\t' '!seen[$$1]++' > $@
	@test -s $@ || { echo "$(LOCALE)wiki corpus is empty — the part extraction produced no documents; check PYTHON deps and $(SITELINKS_MAP)" >&2; exit 1; }
	@cat $(WORK_CORPUS)/*-unmapped.jsonl 2>/dev/null \
		> $(WORK_DIR)/$(LOCALE)wiki_unmapped.jsonl \
		|| touch $(WORK_DIR)/$(LOCALE)wiki_unmapped.jsonl

# Completeness check: every manifest entry must exist and hash-match
$(WIKIPEDIA_STAMP): $(WIKIPEDIA_DIR)/SHA256SUMS
	$(call verify_parts) && touch $@

# 4a. Extract localized SKOS labels (~11M English); $(LOCALE)+mul ONLY — site-fallback
#     labels stay in a separate file so the open vocabs stay $(LOCALE)-labelled
$(SKOS_LABELS_NT): $(WIKIDATA_NT)
	rg -F -e 'skos/core#' $< | rg "@($(LOCALE)|mul) \." | sed 's/@mul/@$(LOCALE)/g' | sed 's/altLabel/hiddenLabel/g' | LC_ALL=C sort -u > $@

# 4a-bis. Extract foreign-language SKOS labels (site-fallback topics only, as
#     hidden labels; consumed by the uncovered vocab files)
$(FALLBACK_LABELS_NT): $(WIKIDATA_NT)
	rg -F -e 'skos/core#' $< | rg -v "@($(LOCALE)|mul) \." | sed 's/core#prefLabel/core#hiddenLabel/g; s/altLabel/hiddenLabel/g' | LC_ALL=C sort -u > $@

# 4b. Extract subclass_of (core) properties (~428K)
$(PROPS_P279_NT): $(WIKIDATA_NT)
	rg -F -e '/prop/direct/P279>' $< | LC_ALL=C sort -u > $@

# 4c. Extract part_of (core) properties (~475K)
$(PROPS_P361_NT): $(WIKIDATA_NT)
	rg -F -e '/prop/direct/P361>' $< | LC_ALL=C sort -u > $@

# 4d. Extract instance_of (class) properties (~10M)
$(PROPS_P31_NT): $(WIKIDATA_NT)
	rg -F -e '/prop/direct/P31>' $< | LC_ALL=C sort -u > $@

# 4e. Extract occupation properties (~3.3M)
$(PROPS_P106_NT): $(WIKIDATA_NT)
	rg -F -e '/prop/direct/P106>' $< | LC_ALL=C sort -u > $@

# Reusable SKOS generator: $(1)=source tsv, $(2)=output .nt, $(3)=group subdir,
# $(4)=optional scheme name override (defaults to the source basename)
define generate_skos_nt
	BASE="$$(basename $1 .tsv)" ; \
	if [ -n "$(4)" ]; then BASE="$(4)"; fi ; \
	if [ -n "$3" ]; then SUBJECT_URI="$(VOCAB_URI)/$3"; else SUBJECT_URI="$(VOCAB_URI)"; fi ; \
	echo "<$$SUBJECT_URI/$$BASE> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://www.w3.org/2004/02/skos/core#ConceptScheme> ." > $2 ; \
	sed "s|.*|& <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://www.w3.org/2004/02/skos/core#Concept> .\n& <http://www.w3.org/2004/02/skos/core#inScheme> <$$SUBJECT_URI/$$BASE> .|" $1 >> $2
	LC_ALL=C join $1 $(SKOS_LABELS_NT) >> $2
	if [ -z "$3" ]; then \
		LC_ALL=C join $1 $(PROPS_P361_NT) | sed 's|<http://www.wikidata.org/prop/direct/P361>|<http://www.w3.org/2004/02/skos/core#related>|g' >> $2 ; \
		LC_ALL=C join $1 $(PROPS_P279_NT) | sed 's|<http://www.wikidata.org/prop/direct/P279>|<http://www.w3.org/2004/02/skos/core#related>|g' >> $2 ; \
	fi
endef

# Core concepts: non-instance subjects from the subclass_of + part_of props
$(WORK_DIR)/core.tsv: $(SKOS_LABELS_NT) $(PROPS_P279_NT) $(PROPS_P361_NT) $(PROPS_P31_NT) $(PROPS_P106_NT)
	cat $(PROPS_P279_NT) $(PROPS_P361_NT) | awk '{print $$1}' | LC_ALL=C sort -u | LC_ALL=C join -v 1 - $(PROPS_P31_NT) | LC_ALL=C join -v 1 - $(PROPS_P106_NT) > $@

# Uncovered concepts per folder: vocab concepts with NO $(LOCALE) sitelink, so no
# $(LOCALE) document can be gold-labelled for them. One list beside each folder's
# own TSVs (core remainder in $(WORK_DIR), group lists beside class/occupation);
# kept as separate vocabularies that are never trained; unloadable/loaded/
# evaluated independently. NB: core.tsv excludes anything with P31/P106, so it is
# disjoint from the class/occupation lists; the group lists may overlap each other.
$(WORK_DIR)/uncovered.tsv: $(WORK_DIR)/core.tsv $(SITELINKS_MAP) | $(WORK_DIR)
	LC_ALL=C join -v 1 $< <(LC_ALL=C sort $(SITELINKS_MAP)) > $@

$(WORK_DIR)/class/uncovered.tsv: $(CLASS_TSVS) $(SITELINKS_MAP) | $(WORK_DIR)/class
	cat $(CLASS_TSVS) \
		| LC_ALL=C sort -u \
		| LC_ALL=C join -v 1 - <(LC_ALL=C sort $(SITELINKS_MAP)) > $@

$(WORK_DIR)/occupation/uncovered.tsv: $(OCCUPATION_TSVS) $(SITELINKS_MAP) | $(WORK_DIR)/occupation
	cat $(OCCUPATION_TSVS) \
		| LC_ALL=C sort -u \
		| LC_ALL=C join -v 1 - <(LC_ALL=C sort $(SITELINKS_MAP)) > $@

# Split each uncovered list into ~UNCOVERED_CHUNK_SIZE-line chunks, keeping the
# group prefix in the chunk name (core-000, class-000, ...); run make again after
# a fresh split to build the per-chunk outputs (see UNCOVERED_* above)
$(WORK_DIR)/uncovered/.split: $(UNCOVERED_LISTS) | $(WORK_DIR)/uncovered
	rm -f $(WORK_DIR)/uncovered/*.tsv
	split -l $(UNCOVERED_CHUNK_SIZE) -d -a 3 $(WORK_DIR)/uncovered.tsv $(WORK_DIR)/uncovered/core-
	split -l $(UNCOVERED_CHUNK_SIZE) -d -a 3 $(WORK_DIR)/class/uncovered.tsv $(WORK_DIR)/uncovered/class-
	split -l $(UNCOVERED_CHUNK_SIZE) -d -a 3 $(WORK_DIR)/occupation/uncovered.tsv $(WORK_DIR)/uncovered/occupation-
	for f in $(WORK_DIR)/uncovered/core-* $(WORK_DIR)/uncovered/class-* $(WORK_DIR)/uncovered/occupation-*; do mv $$f $$f.tsv; done
	touch $@

# Chunk .tsv files are produced by the split above; the stamp check fails when
# a chunk is referenced but the split hasn't run (or was cleaned) yet
$(WORK_DIR)/uncovered/%.tsv: $(WORK_DIR)/uncovered/.split
	@test -f $@

# Never auto-delete these chain intermediates: make would remove them after a
# successful build, forcing an expensive rebuild. NB: .SECONDARY pattern rules need
# make >= 4.3 (macOS ships 3.81), so they are listed by name.
WORK_FULLTEXT_JSONL := $(WORK_FULLTEXT)/core.jsonl $(CLASS_JSONL) $(OCCUPATION_JSONL)
.SECONDARY: $(UNCOVERED_TSVS) \
	$(WORK_DIR)/vocab-class.nt $(WORK_DIR)/vocab-occupation.nt $(WORK_DIR)/vocab-all.nt \
	$(WORK_FULLTEXT_JSONL)

# Generate URI lists: keep subjects of the group's property triples
define extract_concepts
	awk '{print $$1}' "$<" | xargs -I{} rg -F "{}> ." $(1) | awk '{print $$1}' | LC_ALL=C sort -u > $@
endef

$(WORK_DIR)/class/%.tsv: $(ROOT_DIR)/class/%.tsv | $(PROPS_P31_NT) $(WORK_DIR)/class
	$(call extract_concepts,$(PROPS_P31_NT))

$(WORK_DIR)/occupation/%.tsv: $(ROOT_DIR)/occupation/%.tsv | $(PROPS_P106_NT) $(WORK_DIR)/occupation
	$(call extract_concepts,$(PROPS_P106_NT))

# Make SKOS output for core concepts
$(OUT_VOCAB)/core.nt: $(WORK_DIR)/core.tsv | $(OUT_VOCAB)
	$(call generate_skos_nt,$<,$@)

# Make SKOS output for each class
$(OUT_VOCAB)/class/%.nt: $(WORK_DIR)/class/%.tsv | $(OUT_VOCAB)/class $(SKOS_LABELS_NT) $(PROPS_P279_NT) $(PROPS_P361_NT)
	$(call generate_skos_nt,$<,$@,class)

# Make SKOS output for each occupation
$(OUT_VOCAB)/occupation/%.nt: $(WORK_DIR)/occupation/%.tsv | $(OUT_VOCAB)/occupation $(SKOS_LABELS_NT) $(PROPS_P279_NT) $(PROPS_P361_NT)
	$(call generate_skos_nt,$<,$@,occupation)

# Make SKOS output for each uncovered chunk: its own concept scheme
# ($(VOCAB_URI)/uncovered/<chunk>), with foreign labels appended as hidden labels
$(OUT_VOCAB)/uncovered/%.nt: $(WORK_DIR)/uncovered/%.tsv | $(OUT_VOCAB)/uncovered $(SKOS_LABELS_NT) $(PROPS_P279_NT) $(PROPS_P361_NT) $(FALLBACK_LABELS_NT)
	$(call generate_skos_nt,$<,$@,uncovered)
	LC_ALL=C join $< $(FALLBACK_LABELS_NT) >> $@

# Reusable JSONL split generator: $(1)=input jsonl $(2)=output path prefix
define split_jsonl
	cat "$(1)" | awk -v seed="$(RUN_DATE)" -v base="$(2)" 'BEGIN{srand(seed); test_pct=0.1; eval_pct=0.1} {if (rand() < test_pct) print > (base "-test.jsonl"); else if (rand() < test_pct+eval_pct) print > (base "-eval.jsonl"); else print > (base "-train.jsonl")}'
endef

# Filter JSONL by concept using join with URI lists, then strip URI prefix
$(WORK_FULLTEXT)/%.jsonl: $(WORK_DIR)/%.tsv $(WIKIPEDIA_TSV) | $(WORK_FULLTEXT)
	mkdir -p $(dir $@)
	LC_ALL=C join $< $(WIKIPEDIA_TSV) | cut -d' ' -f2- > $@

# Train/eval/test splits: the .stamp targets carry the split recipe; the -train/-eval/
# -test files are written as side effects, and downstream rules depend on the stamps
# (not the split files) — a no-op "remade" jsonl would otherwise retrain every run
$(OUT_FULLTEXT)/.stamps/%.stamp: $(WORK_FULLTEXT)/%.jsonl | $(OUT_FULLTEXT)
	mkdir -p $(dir $@) $(OUT_FULLTEXT)/$(dir $*)
	$(call split_jsonl,$<,$(OUT_FULLTEXT)/$*)
	touch $@

$(OUT_DIR)/stats.tsv: $(FULLTEXT_STAMPS) $(UNCOVERED_LISTS) | $(OUT_DIR)
	$(PYTHON) stats.py $(OUT_DIR) $(SOURCE_DIR) $(WORK_DIR)/$(LOCALE)wiki_unmapped.jsonl $(UNCOVERED_LISTS) > $@

$(OUT_DIR)/sankey.txt: $(OUT_DIR)/stats.tsv | $(OUT_DIR)
	$(PYTHON) sankey.py $(OUT_DIR) $(SOURCE_DIR) > $@

# Reusable Annif project generator: $(1)=source tsv $(2)=group $(3)=output .cfg
define generate_project
	subdir=$$(basename $(1) .tsv); \
	if [ "$(2)" = "core" ]; then \
		proj=wikicore_$(LOCALE)_$(BACKEND)_core; \
		desc="WikiCore $(BACKEND) core"; \
		vocab=wikicore-$(RUN_DATE)-core-$(LOCALE); \
		alt="wikicore-$(RUN_DATE)-core-$(LOCALE)(exclude=*,include_scheme=$(VOCAB_URI)/core)"; \
		be=$(BACKEND); \
	elif [ "$(2)" = "uncovered" ]; then \
		proj=wikicore_$(LOCALE)_$(BACKEND)_uncovered_$(4); \
		desc="WikiCore uncovered $(4)"; \
		vocab=wikicore-$(RUN_DATE)-uncovered-$(4)-$(LOCALE); \
		alt="wikicore-$(RUN_DATE)-uncovered-$(4)-$(LOCALE)(exclude=*,include_scheme=$(VOCAB_URI)/uncovered/$(4))"; \
		be=yake; \
	else \
		proj=wikicore_$(LOCALE)_$(BACKEND)_$(2)_$$subdir; \
		desc="WikiCore $(BACKEND) $(2) $$subdir"; \
		vocab=wikicore-$(RUN_DATE)-$(2)-$$subdir-$(LOCALE); \
		alt="wikicore-$(RUN_DATE)-$(2)-$(LOCALE)(exclude=*,include_scheme=$(VOCAB_URI)/$(2)/$$subdir)"; \
		be=$(BACKEND); \
	fi; \
	{ \
		echo "[$$proj]"; \
		echo "name = $$desc ($(LOCALE))"; \
		echo "backend = $$be"; \
		echo "language = $(LOCALE)"; \
		echo "analyzer = snowball($(LOCALE))"; \
		echo "limit = 20"; \
		echo "threshold = 0"; \
		echo "use_hidden_labels = true"; \
		echo "vocab = $$vocab"; \
		echo "# vocab = $$alt"; \
		echo "# Vocab size: $$(wc -l < $(1))"; \
	} > $(3)
endef

# Reusable Annif ensemble generator: $(1)=group $(2)=sources csv $(3)=output .cfg
define generate_ensemble
	{ \
		echo "[wikicore_$(LOCALE)_ensemble_$(1)]"; \
		echo "name = WikiCore Ensemble $(1) ($(LOCALE))"; \
		echo "backend = ensemble"; \
		echo "language = $(LOCALE)"; \
		echo "limit = 20"; \
		echo "sources = $$(printf '%s\n' $(2) | sed 's/^,//')"; \
		echo "vocab = wikicore-$(RUN_DATE)-$(1)-$(LOCALE)"; \
	} > $(3)
endef

# One config file per project: <project_id>.cfg
$(CORE_CFG): $(WORK_DIR)/core.tsv | $(ANNIF_PROJECTS)
	$(call generate_project,$<,core,$@)

$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_uncovered_%.cfg: $(WORK_DIR)/uncovered/%.tsv | $(ANNIF_PROJECTS)
	$(call generate_project,$<,uncovered,$@,$*)

$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_class_%.cfg: $(WORK_DIR)/class/%.tsv | $(ANNIF_PROJECTS)
	$(call generate_project,$<,class,$@)

$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.cfg: $(WORK_DIR)/occupation/%.tsv | $(ANNIF_PROJECTS)
	$(call generate_project,$<,occupation,$@)

# Ensemble configs: class, occupation, all. Sources: one wikicore_<group>_<x>
# project id per TSV in the group's work dir (core for 'all')
define group_ensemble_recipe
@sources=''; \
	for a in $(WORK_DIR)/$(1)/*; do \
		sources="$$sources,wikicore_$(LOCALE)_$(BACKEND)_$(1)_$$(basename "$$a" .tsv)"; \
	done; \
	$(call generate_ensemble,$(1),$$sources,$(2))
endef

$(ENSEMBLE_CLASS_CFG): $(WORK_DIR)/class | $(ANNIF_PROJECTS)
	$(call group_ensemble_recipe,class,$@)

$(ENSEMBLE_OCCUPATION_CFG): $(WORK_DIR)/occupation | $(ANNIF_PROJECTS)
	$(call group_ensemble_recipe,occupation,$@)

$(ENSEMBLE_ALL_CFG): $(WORK_DIR)/core.tsv $(WORK_DIR)/class $(WORK_DIR)/occupation | $(ANNIF_PROJECTS)
	@sources=wikicore_$(LOCALE)_$(BACKEND)_core; \
	for a in $(WORK_DIR)/class/*; do \
		sources="$$sources,wikicore_$(LOCALE)_$(BACKEND)_class_$$(basename "$$a" .tsv)"; \
	done; \
	for a in $(WORK_DIR)/occupation/*; do \
		sources="$$sources,wikicore_$(LOCALE)_$(BACKEND)_occupation_$$(basename "$$a" .tsv)"; \
	done; \
	$(call generate_ensemble,all,$$sources,$@)

# Reusable Annif actions: vocab/project ids are derived from the target path
define annif_load
	$(ANNIF) load-vocab -p $(ANNIF_PROJECTS) -f -v DEBUG -L $(LOCALE) $(notdir $(@D)) $<
endef

define annif_train
	$(ANNIF) train -p $(ANNIF_PROJECTS) -v DEBUG $(notdir $(@D)) $(1)
	test -n "$$(ls -A $(@D) | grep -v '^$(ANNIF_STAMP)')"
	touch $@
endef

define annif_eval
	$(ANNIF) eval -p $(ANNIF_PROJECTS) -v DEBUG $(basename $(notdir $@)) $< -M $@
endef

define annif_optimize
	$(ANNIF) optimize -p $(ANNIF_PROJECTS) -v DEBUG $(basename $(notdir $@)) $< -r $@
endef

# Loaded vocabs: $(ANNIF_VOCABS)/<vocab_id>/subjects.ttl
$(CORE_LOADED): $(OUT_VOCAB)/core.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

# Uncovered vocabs: concepts with a fallback sitelink but no
# $(LOCALE) sitelink, so no $(LOCALE) documents can label them — no train rule.
# Reload manually if the ensemble later opts for a doc-hungry backend.
$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-uncovered-%-$(LOCALE)/subjects.ttl: $(OUT_VOCAB)/uncovered/%.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-class-%-$(LOCALE)/subjects.ttl: $(OUT_VOCAB)/class/%.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-occupation-%-$(LOCALE)/subjects.ttl: $(OUT_VOCAB)/occupation/%.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

# Combined class/occupation/all vocabularies: cat-ed from the per-group .nt
# files into working.nosync (temporary) and loaded under the ensemble vocab ids
# NB: .SECONDARY keeps the cat-ed files from being deleted between builds
$(WORK_DIR)/vocab-class.nt: $(CLASS_VOCABS) | $(WORK_DIR)
	cat $^ > $@

$(WORK_DIR)/vocab-occupation.nt: $(OCCUPATION_VOCABS) | $(WORK_DIR)
	cat $^ > $@

$(WORK_DIR)/vocab-all.nt: $(OUT_VOCAB)/core.nt $(WORK_DIR)/vocab-class.nt $(WORK_DIR)/vocab-occupation.nt
	cat $^ > $@

$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-class-$(LOCALE)/subjects.ttl: $(WORK_DIR)/vocab-class.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-occupation-$(LOCALE)/subjects.ttl: $(WORK_DIR)/vocab-occupation.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-all-$(LOCALE)/subjects.ttl: $(WORK_DIR)/vocab-all.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

# Trained projects: $(ANNIF_MODELS)/<project_id>/ (model files written by Annif). NB:
# these depend on the .stamp targets (not the split .jsonl files, which the split
# recipe writes as side effects) — a no-op "remade" jsonl would retrain on every run
$(CORE_MODEL): $(CORE_LOADED) $(OUT_FULLTEXT)/.stamps/core.stamp | $(ANNIF_PROJECTS)
	$(call annif_train,$(OUT_FULLTEXT)/core-train.jsonl)

$(ANNIF_MODELS)/wikicore_$(LOCALE)_$(BACKEND)_class_%/$(ANNIF_STAMP): $(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-class-%-$(LOCALE)/subjects.ttl $(OUT_FULLTEXT)/.stamps/class/%.stamp | $(ANNIF_PROJECTS)
	$(call annif_train,$(OUT_FULLTEXT)/class/$*-train.jsonl)

$(ANNIF_MODELS)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%/$(ANNIF_STAMP): $(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-occupation-%-$(LOCALE)/subjects.ttl $(OUT_FULLTEXT)/.stamps/occupation/%.stamp | $(ANNIF_PROJECTS)
	$(call annif_train,$(OUT_FULLTEXT)/occupation/$*-train.jsonl)

# Evaluated projects: $(ANNIF_EVAL)/<project_id>.json
$(CORE_EVAL_JSON): $(OUT_FULLTEXT)/.stamps/core.stamp | $(ANNIF_EVAL)
	$(call annif_eval)

$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_class_%.json: $(OUT_FULLTEXT)/.stamps/class/%.stamp | $(ANNIF_EVAL)
	$(call annif_eval)

$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.json: $(OUT_FULLTEXT)/.stamps/occupation/%.stamp | $(ANNIF_EVAL)
	$(call annif_eval)

# Optimized projects: $(ANNIF_EVAL)/<project_id>.tsv
$(CORE_EVAL_TSV): $(OUT_FULLTEXT)/.stamps/core.stamp | $(ANNIF_EVAL)
	$(call annif_optimize)

$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_class_%.tsv: $(OUT_FULLTEXT)/.stamps/class/%.stamp | $(ANNIF_EVAL)
	$(call annif_optimize)

$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.tsv: $(OUT_FULLTEXT)/.stamps/occupation/%.stamp | $(ANNIF_EVAL)
	$(call annif_optimize)

$(WORK_DIR) $(WORK_DIR)/class $(WORK_DIR)/occupation $(WORK_DIR)/uncovered \
$(WORK_CORPUS) $(WORK_FULLTEXT) $(WORK_FULLTEXT)/class $(WORK_FULLTEXT)/occupation \
$(OUT_DIR) $(OUT_VOCAB) $(OUT_VOCAB)/class $(OUT_VOCAB)/occupation \
$(OUT_VOCAB)/uncovered \
$(OUT_FULLTEXT) $(OUT_FULLTEXT)/class $(OUT_FULLTEXT)/occupation \
$(ANNIF_PROJECTS) $(ANNIF_VOCABS) $(ANNIF_EVAL):
	mkdir -p $@
