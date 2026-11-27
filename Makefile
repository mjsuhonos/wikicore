SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c
.PHONY: default data download vocab fulltext annif config load train eval optimize compress decompress stats sankey

# Options
LOCALE    ?= en
# Cross-lingual vocab fallback (internal constant; edit here to change or set
# empty to disable): concepts present in the FALLBACK_LOCALE corpus (default en)
# are kept in the $(LOCALE) vocabulary with their fr/mul labels even when no
# $(LOCALE) document exists (they stay untrained).
FALLBACK_LOCALE := en
# Add paragraph-link QIDs to each document's subjects array as bare Wikidata
# URIs (no labels) — cross-subject gold labels for vocab concepts mentioned in
# the text. Off by default: orthogonal to the vocab itself. Set to true to
# enrich training data; concepts without $(LOCALE) sitelinks stay untrained.
LINK_SUBJECTS ?= false
# Annif backend for core/class/occupation projects (internal constant; edit
# here to switch, eg. to omikuji). Uncovered projects are always zero-shot yake.
BACKEND   := mllm
RUN_DATE  ?= $(shell date +%Y%m%d)
VOCAB_URI := https://wikicore.ca/$(RUN_DATE)
# Union of locales to scan for sitelinks; sort dedupes when FALLBACK == LOCALE
space := $(empty) $(empty)
SITE_LOCALES := $(if $(FALLBACK_LOCALE),$(subst $(space),|,$(sort $(FALLBACK_LOCALE) $(LOCALE))),$(LOCALE))

# Paths
ROOT_DIR         := $(PWD)
# Annif executable (internal constant; edit here if the Annif venv lives elsewhere)
ANNIF            := $(ROOT_DIR)/../Annif.nosync/.venv/bin/annif
SOURCE_DIR       := $(ROOT_DIR)/source.nosync
WORK_DIR         := $(ROOT_DIR)/working.nosync
OUT_DIR          := $(ROOT_DIR)/wikicore-$(RUN_DATE)-$(LOCALE)
OCCUPATION_FILES := $(wildcard $(ROOT_DIR)/occupation/*.tsv)
CLASS_FILES      := $(wildcard $(ROOT_DIR)/class/*.tsv)

# Input dumps
# NB: very large! A full Wikidata RDF dump (latest-all.nt.gz) is >1TB uncompressed
# and must be downloaded & placed in $(SOURCE_DIR) manually; override the path here:
#   make data LOCALE=fr WIKIDATA_GZ=$(SOURCE_DIR)/wikidata-<date>-all.nt.gz
# NB: truthy dumps (wikidata-<date>-truthy-BETA.nt.gz) contain NO Wikipedia
# sitelinks and will yield an empty sitelinks map / corpus.
WIKIDATA_GZ      ?= $(SOURCE_DIR)/latest-all.nt.gz

# Wikipedia dumps: new-style MediaWiki Content File Exports, one *directory* of
# standalone part XML files per wiki & date (legacy single-file dumps sunset 2027-01):
#   https://dumps.wikimedia.org/other/mediawiki_content_current/<wiki_id>/<date>/xml/bzip2/
# Local-first: if parts already sit in $(WIKIPEDIA_DIR), 'make download' just
# verifies them; otherwise the remote index is scanned for the newest export.
# The export actually used is recorded in $(EXPORT_STAMP).
WIKIPEDIA_HOST    := https://dumps.wikimedia.org
# Wikipedia wiki_id: <LOCALE>wiki (eg. frwiki); LOCALE stays separate from RUN_DATE
WIKIPEDIA_WIKI_ID := $(LOCALE)wiki
WIKIPEDIA_INDEX   := $(WIKIPEDIA_HOST)/other/mediawiki_content_current/$(WIKIPEDIA_WIKI_ID)
# NB: the legacy wildcard catches in-flight exports named <wiki_id>-<date>
WIKIPEDIA_DIR     := $(firstword $(wildcard $(SOURCE_DIR)/$(LOCALE) $(SOURCE_DIR)/$(WIKIPEDIA_WIKI_ID)-*))
ifeq ($(WIKIPEDIA_DIR),)
WIKIPEDIA_DIR     := $(SOURCE_DIR)/$(LOCALE)
endif
WIKIPEDIA_PARTS   := $(wildcard $(WIKIPEDIA_DIR)/*.xml.bz2)
WIKIPEDIA_STAMP   := $(WIKIPEDIA_DIR)/.complete
EXPORT_STAMP      := $(WIKIPEDIA_DIR)/.export-date
SHASUM            := $(shell command -v sha256sum || command -v shasum)
# Apple's sha256sum has no -a option; perl's shasum defaults to SHA-1, so it needs -a 256
SHASUM_OPT        := $(if $(findstring shasum,$(notdir $(SHASUM))),-a 256,)

# Extracted files
# Union sitelinks map: $(FALLBACK_LOCALE) + $(LOCALE), scanned in one dump pass;
# $1 = QID URI, $2 = sitelink URL (angle brackets preserved)
UNION_SITELINKS  := $(WORK_DIR)/wikicore-sitelinks-union.tsv
SITELINKS_MAP    := $(WORK_DIR)/$(LOCALE)wiki_sitelinks.tsv
WIKIDATA_NT      := $(WORK_DIR)/$(LOCALE)wiki_wikidata.nt
WIKIPEDIA_TSV    := $(WORK_DIR)/$(LOCALE)wiki_corpus.tsv
WORK_CORPUS      := $(WORK_DIR)/$(LOCALE)wiki-parts
CORPUS_PARTS     := $(patsubst $(WIKIPEDIA_DIR)/%.xml.bz2,$(WORK_CORPUS)/%.tsv,$(WIKIPEDIA_PARTS))
# Concept URI lists generated from the class/occupation source files; real file
# prerequisites (not just directories) so parallel builds order correctly
CLASS_TSVS       := $(patsubst $(ROOT_DIR)/class/%.tsv,$(WORK_DIR)/class/%.tsv,$(CLASS_FILES))
OCCUPATION_TSVS  := $(patsubst $(ROOT_DIR)/occupation/%.tsv,$(WORK_DIR)/occupation/%.tsv,$(OCCUPATION_FILES))

# Uncovered chunks: $(WORK_DIR)/uncovered.tsv split into ~UNCOVERED_CHUNK_SIZE-
# line chunks ($(WORK_DIR)/uncovered/uncovered-NNN.tsv), each with its own SKOS
# vocab, Annif project config and vocabulary id. The chunk count derives from
# the uncovered.tsv line count at parse time, so run make again after
# uncovered.tsv is (re)built for new chunks to be picked up.
UNCOVERED_CHUNK_SIZE := 100000
UNCOVERED_LINES     := $(shell wc -l < $(WORK_DIR)/uncovered.tsv 2>/dev/null || echo 0)

# SKOS files
SKOS_LABELS_NT   := $(WORK_DIR)/wikicore-skos-labels-$(LOCALE).nt
# Non-$(LOCALE) labels (FALLBACK_LOCALE etc.) for uncovered concepts: matched
# against $(LOCALE) text by the zero-shot project via use_hidden_labels
# (YAKE matches on label strings + analyzer stems; the language tag is ignored)
FALLBACK_LABELS_NT := $(WORK_DIR)/wikicore-skos-labels-fallback-$(LOCALE).nt
PROPS_P31_NT     := $(WORK_DIR)/wikicore-P31.nt
PROPS_P106_NT    := $(WORK_DIR)/wikicore-P106.nt
PROPS_P279_NT    := $(WORK_DIR)/wikicore-P279.nt
PROPS_P361_NT    := $(WORK_DIR)/wikicore-P361.nt
OUT_VOCAB        := $(OUT_DIR)/vocab

# JSONL Fulltext files
WORK_FULLTEXT    := $(WORK_DIR)/fulltext
OUT_FULLTEXT     := $(OUT_DIR)/fulltext

# Annif files
ANNIF_DATADIR    := $(OUT_DIR)/data
ANNIF_PROJECTS   := $(OUT_DIR)/projects.d
ANNIF_VOCABS     := $(ANNIF_DATADIR)/vocabs
ANNIF_MODELS     := $(ANNIF_DATADIR)/projects
ANNIF_EVAL       := $(ANNIF_DATADIR)/eval
ANNIF_STAMP      := .trained
export ANNIF_DATADIR

# Uncovered chunk stems/paths; UNCOVERED_N derives from the uncovered.tsv line
# count at parse time, so run make again after uncovered.tsv is (re)built for
# new chunks to be picked up
UNCOVERED_N      := $(shell awk 'BEGIN{print int(($(UNCOVERED_LINES)+$(UNCOVERED_CHUNK_SIZE)-1)/$(UNCOVERED_CHUNK_SIZE))}')
UNCOVERED_STEMS  := $(shell awk 'BEGIN{for(i=0;i<$(UNCOVERED_N);i++) printf "%03d ", i}')
UNCOVERED_VOCABS := $(addprefix $(OUT_VOCAB)/uncovered/uncovered-,$(addsuffix .nt,$(UNCOVERED_STEMS)))
UNCOVERED_CFGS   := $(addprefix $(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_uncovered_,$(addsuffix .cfg,$(UNCOVERED_STEMS)))
UNCOVERED_LOADED := $(addprefix $(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-uncovered-,$(addsuffix -$(LOCALE)/subjects.ttl,$(UNCOVERED_STEMS)))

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
	@echo "	train		Train Annif projects (mllm; yake/uncovered not trained)"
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
	@echo "Internal constants (edit the Makefile): BACKEND, FALLBACK_LOCALE, ANNIF"
	@echo ""

# Data targets
#    Time: 2h on M4/10
data:		vocab fulltext stats sankey
			@echo "  LOCALE=$(LOCALE)"
			@echo "  RUN_DATE=$(RUN_DATE)"

vocab:		$(OUT_VOCAB)/core.nt \
			$(UNCOVERED_VOCABS) \
			$(patsubst $(ROOT_DIR)/class/%.tsv,$(OUT_VOCAB)/class/%.nt,$(CLASS_FILES)) \
			$(patsubst $(ROOT_DIR)/occupation/%.tsv,$(OUT_VOCAB)/occupation/%.nt,$(OCCUPATION_FILES))

fulltext: 	$(OUT_FULLTEXT)/core.stamp \
			$(patsubst $(ROOT_DIR)/class/%.tsv,$(OUT_FULLTEXT)/class/%.stamp,$(CLASS_FILES)) \
			$(patsubst $(ROOT_DIR)/occupation/%.tsv,$(OUT_FULLTEXT)/occupation/%.stamp,$(OCCUPATION_FILES)) \

stats:		$(OUT_DIR)/stats.tsv

sankey:		$(OUT_DIR)/sankey.txt

# Annif targets
annif:		config load train
			@echo "  LOCALE=$(LOCALE)"
			@echo "  RUN_DATE=$(RUN_DATE)"
			@echo "  BACKEND=$(BACKEND)"

config:		$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_core.cfg \
			$(UNCOVERED_CFGS) \
			$(patsubst $(ROOT_DIR)/class/%.tsv,$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_class_%.cfg,$(CLASS_FILES)) \
			$(patsubst $(ROOT_DIR)/occupation/%.tsv,$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.cfg,$(OCCUPATION_FILES)) \
			$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_ensemble_class.cfg \
			$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_ensemble_occupation.cfg \
			$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_ensemble_all.cfg \

# NB: uncovered projects are zero-shot (yake: keyphrase matching, no document
# training) and are loaded/built per chunk; see the uncovered targets above
# NB: the class/occupation/all vocabularies are cat-ed from the per-group .nt
# files into working.nosync and loaded under the vocab ids the ensemble
# configs reference; parsing the 'all' union RDF is RAM-heavy
load:		$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-core-$(LOCALE)/subjects.ttl \
			$(UNCOVERED_LOADED) \
			$(patsubst $(ROOT_DIR)/class/%.tsv,$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-class-%-$(LOCALE)/subjects.ttl,$(CLASS_FILES)) \
			$(patsubst $(ROOT_DIR)/occupation/%.tsv,$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-occupation-%-$(LOCALE)/subjects.ttl,$(OCCUPATION_FILES)) \
			$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-class-$(LOCALE)/subjects.ttl \
			$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-occupation-$(LOCALE)/subjects.ttl \
			$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-all-$(LOCALE)/subjects.ttl

train:		$(ANNIF_MODELS)/wikicore_$(LOCALE)_$(BACKEND)_core/$(ANNIF_STAMP) \
			$(patsubst $(ROOT_DIR)/class/%.tsv,$(ANNIF_MODELS)/wikicore_$(LOCALE)_$(BACKEND)_class_%/$(ANNIF_STAMP),$(CLASS_FILES)) \
			$(patsubst $(ROOT_DIR)/occupation/%.tsv,$(ANNIF_MODELS)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%/$(ANNIF_STAMP),$(OCCUPATION_FILES))

eval:		$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_core.json \
			$(patsubst $(ROOT_DIR)/class/%.tsv,$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_class_%.json,$(CLASS_FILES)) \
			$(patsubst $(ROOT_DIR)/occupation/%.tsv,$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.json,$(OCCUPATION_FILES)) \

optimize:	$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_core.tsv \
			$(patsubst $(ROOT_DIR)/class/%.tsv,$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_class_%.tsv,$(CLASS_FILES)) \
			$(patsubst $(ROOT_DIR)/occupation/%.tsv,$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.tsv,$(OCCUPATION_FILES)) \

# Github GZip targets / Dump downloads
# Local-first: verified local parts are reused as-is; otherwise the remote
# index is scanned for the newest available export (no date guessing — the
# ~7-day publish lag means a derived date could point at an unpublished
# export). The export actually used is recorded in $(EXPORT_STAMP) as
# simple provenance; exports verified before the stamp existed are backfilled
# from the part filenames on the next download.
# Shell snippet: infer the export date from the first local part filename.
# NB: single $ so $(firstword ...) expands during $(call) expansion; $(call)
# output is not re-expanded by make
define export_date_from_parts
basename $(firstword $(WIKIPEDIA_PARTS)) | sed 's/^$(WIKIPEDIA_WIKI_ID)-//;s/-p[0-9]*p[0-9]*\.xml\.bz2$$//'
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
		cd $(WIKIPEDIA_DIR) && $(SHASUM) $(SHASUM_OPT) --check SHA256SUMS && touch $(WIKIPEDIA_STAMP); \
	else \
		date=$$(wget -q -O - $(WIKIPEDIA_INDEX)/ | sed -n 's|.*href="\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)/".*|\1|p' | sort | tail -1); \
		[ -n "$$date" ] || { echo "  Export: no exports listed at $(WIKIPEDIA_INDEX)/" >&2; exit 1; }; \
		echo "  Export: $(WIKIPEDIA_WIKI_ID) $$date (newest available; recorded in $(EXPORT_STAMP))"; \
		echo "$$date" > $(EXPORT_STAMP); \
		mkdir -p $(WIKIPEDIA_DIR); \
		wget -q -O $(WIKIPEDIA_DIR)/SHA256SUMS $(WIKIPEDIA_INDEX)/$$date/xml/bzip2/SHA256SUMS; \
		cd $(WIKIPEDIA_DIR); \
		for part in $$(awk '{print $$NF}' SHA256SUMS); do wget -c -q $(WIKIPEDIA_INDEX)/$$date/xml/bzip2/$$part; done; \
		$(SHASUM) $(SHASUM_OPT) --check SHA256SUMS && touch $(WIKIPEDIA_STAMP); \
	fi

compress: $(OUT_VOCAB) $(OUT_FULLTEXT)
	# Vocabularies
	find $(OUT_VOCAB) -maxdepth 2 -type f -name "*.nt" -exec pigz -k -f {} \;
	# Corpus
	find $(OUT_FULLTEXT) -maxdepth 2 -type f -name "*.jsonl" -exec pigz -k -f {} \;

decompress:
	find $(OUT_DIR) -maxdepth 3 -type f -name "*.gz" -exec pigz -dk -f {} \;

# 1. Extract URIs with Wikipedia sitelinks (10M unfiltered; 7.4M filtered)
#    Scan once for the union of $(FALLBACK_LOCALE) + $(LOCALE); the union feeds
#    step 2 (vocab completeness fallback), the $(LOCALE)-only map feeds step 3
#    (corpus) so document extraction keeps its original semantics
#    This also filters out structural Wikidata statements
#    Time: 20 min on M4/10
# Reusable content-stability guard: replace $@ only when the rebuilt content
# differs, preserving its mtime — so content-identical rebuilds (eg. after an
# upstream re-run) don't cascade into the expensive corpus chain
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

$(SITELINKS_MAP): $(UNION_SITELINKS)
	awk -F'\t' '$$2 ~ /^<https:\/\/$(LOCALE)\.wikipedia\.org\//' $< > $@.tmp
	$(replace_if_changed)

# 2. Extract N-triples with subject URIs having en|fr sitelinks (25M)
#    NB: keeps skos labels in ALL site locales (en labels for uncovered topics)
#    Time: 23 min on M4/10
$(WIKIDATA_NT): $(WIKIDATA_GZ) | $(UNION_SITELINKS)
	pigz -dc $< \
		| rg -e '/prop/direct/(P31|P279|P361|P106)>|skos/core#.*"@($(SITE_LOCALES)|mul) \.' \
		| awk -v sf=$(UNION_SITELINKS) 'BEGIN{while((getline<sf)>0)sl[$$1]=1}{if($$1 in sl)print}' \
		> $@

# 3. Build JSONL corpus for Wikipedia documents (~7.1M pages for en)
#    New-style part files are self-contained XML exports: process each in parallel,
#    then merge with a single sorted pass (sort -u) and dedupe by document URI
#    Time: 1h 30min on M4/10 for full enwiki
$(WORK_CORPUS)/%.tsv: $(WIKIPEDIA_DIR)/%.xml.bz2 $(SITELINKS_MAP) | $(WORK_CORPUS)
	lbzip2 -dc $< | python3 wiki2jsonl.py $(SITELINKS_MAP) $(LOCALE) $(WORK_CORPUS)/$*-unmapped.jsonl $(LINK_SUBJECTS) > $@

$(WIKIPEDIA_TSV): $(WIKIPEDIA_STAMP) $(CORPUS_PARTS)
	@test -n "$(CORPUS_PARTS)" \
		|| { echo "No $(LOCALE)wiki part files in $(WIKIPEDIA_DIR); run 'make download'" >&2; exit 1; }
	@for f in $(notdir $(CORPUS_PARTS)); do \
		rg -qF "$${f%.tsv}.xml.bz2" $(WIKIPEDIA_DIR)/SHA256SUMS \
			|| { echo "Stray part not in SHA256SUMS: $${f%.tsv}.xml.bz2" >&2; exit 1; }; \
	done
	cat $(CORPUS_PARTS) | LC_ALL=C sort -u | awk -F'\t' '!seen[$$1]++' > $@
	@cat $(WORK_CORPUS)/*-unmapped.jsonl 2>/dev/null \
		> $(WORK_DIR)/$(LOCALE)wiki_unmapped.jsonl \
		|| touch $(WORK_DIR)/$(LOCALE)wiki_unmapped.jsonl

# Completeness check: every manifest entry must exist and hash-match
$(WIKIPEDIA_STAMP): $(WIKIPEDIA_DIR)/SHA256SUMS
	cd $(WIKIPEDIA_DIR) && $(SHASUM) $(SHASUM_OPT) --check SHA256SUMS && touch $@

# 4a. Extract localized SKOS labels (~11M English)
#     NB: $(LOCALE)+mul ONLY — site-fallback labels are kept in separate file
#     below so the open vocabs stay $(LOCALE)-labelled
$(SKOS_LABELS_NT): $(WIKIDATA_NT)
	rg -F -e 'skos/core#' $< | rg "@($(LOCALE)|mul) \." | sed 's/@mul/@$(LOCALE)/g' | sed 's/altLabel/hiddenLabel/g' | LC_ALL=C sort -u > $@

# 4a-bis. Extract foreign-language SKOS labels (site-fallback topics only, as
#     hidden labels; consumed by vocab/uncovered/uncovered-NNN.nt)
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

# Reusable SKOS generator
define generate_skos_nt
	BASE="$$(basename $1 .tsv)" ; \
	if [ -n "$3" ]; then SUBJECT_URI="$(VOCAB_URI)/$3"; else SUBJECT_URI="$(VOCAB_URI)"; fi ; \
	echo "<$$SUBJECT_URI/$$BASE> <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://www.w3.org/2004/02/skos/core#ConceptScheme> ." > $2 ; \
	sed "s|.*|& <http://www.w3.org/1999/02/22-rdf-syntax-ns#type> <http://www.w3.org/2004/02/skos/core#Concept> .\n& <http://www.w3.org/2004/02/skos/core#inScheme> <$$SUBJECT_URI/$$BASE> .|" $1 >> $2
	LC_ALL=C join $1 $(SKOS_LABELS_NT) >> $2
	if [ -z "$3" ]; then \
		LC_ALL=C join $1 $(PROPS_P361_NT) | sed 's|<http://www.wikidata.org/prop/direct/P361>|<http://www.w3.org/2004/02/skos/core#related>|g' >> $2 ; \
		LC_ALL=C join $1 $(PROPS_P279_NT) | sed 's|<http://www.wikidata.org/prop/direct/P279>|<http://www.w3.org/2004/02/skos/core#related>|g' >> $2 ; \
	fi
endef

# Generate URI lists for each concept (non-instance)
$(WORK_DIR)/core.tsv: $(SKOS_LABELS_NT) $(PROPS_P279_NT) $(PROPS_P361_NT) $(PROPS_P31_NT) $(PROPS_P106_NT)
	cat $(PROPS_P279_NT) $(PROPS_P361_NT) | awk '{print $$1}' | LC_ALL=C sort -u | LC_ALL=C join -v 1 - $(PROPS_P31_NT) | LC_ALL=C join -v 1 - $(PROPS_P106_NT) > $@

# Uncovered concepts: the FALLBACK_LOCALE (union) delta — concepts in the
# core/class/occupation lists that have NO $(LOCALE) sitelink, so no $(LOCALE)
# document can be gold-labelled for them. Kept as a separate vocabulary for a
# zero-shot backend (eg. mllm); unloadable/trained/evaluated independently.
$(WORK_DIR)/uncovered.tsv: $(WORK_DIR)/core.tsv $(CLASS_TSVS) $(OCCUPATION_TSVS) $(SITELINKS_MAP) | $(WORK_DIR)
	cat $(WORK_DIR)/core.tsv $(CLASS_TSVS) $(OCCUPATION_TSVS) \
		| LC_ALL=C sort -u \
		| LC_ALL=C join -v 1 - <(LC_ALL=C sort $(SITELINKS_MAP)) > $@

# Split the uncovered list into ~$(UNCOVERED_CHUNK_SIZE)-line chunks; each chunk
# gets its own SKOS vocab, Annif project config and vocabulary id. Run make
# again after a fresh split to build the per-chunk outputs.
$(WORK_DIR)/uncovered/.split: $(WORK_DIR)/uncovered.tsv | $(WORK_DIR)/uncovered
	rm -f $(WORK_DIR)/uncovered/uncovered-*.tsv
	split -l $(UNCOVERED_CHUNK_SIZE) -d -a 3 $< $(WORK_DIR)/uncovered/uncovered-
	for f in $(WORK_DIR)/uncovered/uncovered-*; do mv $$f $$f.tsv; done
	touch $@

# Chunk .tsv files are produced by the split above; the stamp check fails when
# a chunk is referenced but the split hasn't run (or was cleaned) yet
$(WORK_DIR)/uncovered/uncovered-%.tsv: $(WORK_DIR)/uncovered/.split
	@test -f $@

# Never auto-delete the chunk .tsv files, the cat-ed combined vocab .nt files
# or the WORK fulltext files: they are chain intermediates that make would
# otherwise remove after a successful build, forcing an expensive rebuild.
# NB: pattern rules in .SECONDARY/.PRECIOUS need make >= 4.3 (macOS ships 3.81),
# so these are listed by name
WORK_FULLTEXT_JSONL := $(WORK_FULLTEXT)/core.jsonl \
	$(patsubst $(ROOT_DIR)/class/%.tsv,$(WORK_FULLTEXT)/class/%.jsonl,$(CLASS_FILES)) \
	$(patsubst $(ROOT_DIR)/occupation/%.tsv,$(WORK_FULLTEXT)/occupation/%.jsonl,$(OCCUPATION_FILES))
.SECONDARY: $(addprefix $(WORK_DIR)/uncovered/uncovered-,$(addsuffix .tsv,$(UNCOVERED_STEMS))) \
	$(WORK_DIR)/vocab-class.nt $(WORK_DIR)/vocab-occupation.nt $(WORK_DIR)/vocab-all.nt \
	$(WORK_FULLTEXT_JSONL)

# Generate URI lists for each class
$(WORK_DIR)/class/%.tsv: $(ROOT_DIR)/class/%.tsv | $(PROPS_P31_NT) $(WORK_DIR)/class
	awk '{print $$1}' "$<" | xargs -I{} rg -F "{}> ." $(PROPS_P31_NT) | awk '{print $$1}' | LC_ALL=C sort -u > $@

# Generate URI lists for each occupation
$(WORK_DIR)/occupation/%.tsv: $(ROOT_DIR)/occupation/%.tsv | $(PROPS_P106_NT) $(WORK_DIR)/occupation
	awk '{print $$1}' "$<" | xargs -I{} rg -F "{}> ." $(PROPS_P106_NT) | awk '{print $$1}' | LC_ALL=C sort -u > $@

# Make SKOS output for core concepts
$(OUT_VOCAB)/core.nt: $(WORK_DIR)/core.tsv | $(OUT_VOCAB)
	$(call generate_skos_nt,$<,$@)

# Make SKOS output for each class
$(OUT_VOCAB)/class/%.nt: $(WORK_DIR)/class/%.tsv | $(OUT_VOCAB)/class $(SKOS_LABELS_NT) $(PROPS_P279_NT) $(PROPS_P361_NT)
	$(call generate_skos_nt,$<,$@,class)

# Make SKOS output for each occupation
$(OUT_VOCAB)/occupation/%.nt: $(WORK_DIR)/occupation/%.tsv | $(OUT_VOCAB)/occupation $(SKOS_LABELS_NT) $(PROPS_P279_NT) $(PROPS_P361_NT)
	$(call generate_skos_nt,$<,$@,occupation)

# Make SKOS output for each uncovered chunk; each chunk is its own concept
# scheme ($(VOCAB_URI)/uncovered/<stem>) with foreign-language labels (en etc.)
# appended as hidden labels
$(OUT_VOCAB)/uncovered/uncovered-%.nt: $(WORK_DIR)/uncovered/uncovered-%.tsv | $(OUT_VOCAB)/uncovered $(SKOS_LABELS_NT) $(PROPS_P279_NT) $(PROPS_P361_NT) $(FALLBACK_LABELS_NT)
	$(call generate_skos_nt,$<,$@,uncovered)
	LC_ALL=C join $< $(FALLBACK_LABELS_NT) >> $@

# Reusable JSONL split generator: $(1)=input jsonl $(2)=output dir $(3)=basename
define split_jsonl
	cat "$(1)" | awk -v seed="$(RUN_DATE)" -v dir="$(2)" -v base="$(3)" 'BEGIN{srand(seed); test_pct=0.1; eval_pct=0.1} {if (rand() < test_pct) print > (dir "/" base "-test.jsonl"); else if (rand() < test_pct+eval_pct) print > (dir "/" base "-eval.jsonl"); else print > (dir "/" base "-train.jsonl")}'
endef

# Filter JSONL by concept using join with URI lists, then strip URI prefix
$(WORK_FULLTEXT)/core.jsonl: $(WORK_DIR)/core.tsv $(WIKIPEDIA_TSV) | $(WORK_FULLTEXT)
	LC_ALL=C join $< $(WIKIPEDIA_TSV) | cut -d' ' -f2- > $@

$(WORK_FULLTEXT)/class/%.jsonl: $(WORK_DIR)/class/%.tsv $(WIKIPEDIA_TSV) | $(WORK_FULLTEXT)/class
	LC_ALL=C join $< $(WIKIPEDIA_TSV) | cut -d' ' -f2- > $@

$(WORK_FULLTEXT)/occupation/%.jsonl: $(WORK_DIR)/occupation/%.tsv $(WIKIPEDIA_TSV) | $(WORK_FULLTEXT)/occupation
	LC_ALL=C join $< $(WIKIPEDIA_TSV) | cut -d' ' -f2- > $@

# Generate train/eval/test splits: the .stamp targets carry the split recipe
# and the -train/-eval/-test files are written as side effects; downstream
# rules depend on the stamps (not the split files) for idempotency
$(OUT_FULLTEXT)/%.stamp: $(WORK_FULLTEXT)/%.jsonl | $(OUT_FULLTEXT)
	$(call split_jsonl,$<,$(OUT_FULLTEXT),$*)
	touch $@

$(OUT_FULLTEXT)/class/%.stamp: $(WORK_FULLTEXT)/class/%.jsonl | $(OUT_FULLTEXT)/class
	$(call split_jsonl,$<,$(OUT_FULLTEXT)/class,$*)
	touch $@

$(OUT_FULLTEXT)/occupation/%.stamp: $(WORK_FULLTEXT)/occupation/%.jsonl | $(OUT_FULLTEXT)/occupation
	$(call split_jsonl,$<,$(OUT_FULLTEXT)/occupation,$*)
	touch $@

$(OUT_DIR)/stats.tsv: $(OUT_FULLTEXT)/core.stamp \
		$(patsubst $(ROOT_DIR)/class/%.tsv,$(OUT_FULLTEXT)/class/%.stamp,$(CLASS_FILES)) \
		$(patsubst $(ROOT_DIR)/occupation/%.tsv,$(OUT_FULLTEXT)/occupation/%.stamp,$(OCCUPATION_FILES)) | $(OUT_DIR)
	python3 stats.py $(OUT_DIR) $(SOURCE_DIR) $(WORK_DIR)/$(LOCALE)wiki_unmapped.jsonl > $@

$(OUT_DIR)/sankey.txt: $(OUT_DIR)/stats.tsv | $(OUT_DIR)
	python3 sankey.py $(OUT_DIR) $(SOURCE_DIR) > $@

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
$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_core.cfg: $(WORK_DIR)/core.tsv | $(ANNIF_PROJECTS)
	$(call generate_project,$<,core,$@)

$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_uncovered_%.cfg: $(WORK_DIR)/uncovered/uncovered-%.tsv | $(ANNIF_PROJECTS)
	$(call generate_project,$<,uncovered,$@,$*)

$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_class_%.cfg: $(WORK_DIR)/class/%.tsv | $(ANNIF_PROJECTS)
	$(call generate_project,$<,class,$@)

$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.cfg: $(WORK_DIR)/occupation/%.tsv | $(ANNIF_PROJECTS)
	$(call generate_project,$<,occupation,$@)

# One config file per ensemble: class, occupation, all
$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_ensemble_class.cfg: $(WORK_DIR)/class | $(ANNIF_PROJECTS)
	@sources=''; \
	for a in $</*; do \
		sources="$$sources,wikicore_$(LOCALE)_$(BACKEND)_class_$$(basename "$$a" .tsv)"; \
	done; \
	$(call generate_ensemble,class,$$sources,$@)

$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_ensemble_occupation.cfg: $(WORK_DIR)/occupation | $(ANNIF_PROJECTS)
	@sources=''; \
	for a in $</*; do \
		sources="$$sources,wikicore_$(LOCALE)_$(BACKEND)_occupation_$$(basename "$$a" .tsv)"; \
	done; \
	$(call generate_ensemble,occupation,$$sources,$@)

$(ANNIF_PROJECTS)/wikicore_$(LOCALE)_ensemble_all.cfg: $(WORK_DIR)/core.tsv $(WORK_DIR)/class $(WORK_DIR)/occupation | $(ANNIF_PROJECTS)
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
$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-core-$(LOCALE)/subjects.ttl: $(OUT_VOCAB)/core.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

# Uncovered (zero-shot) vocab: concepts with an en-sitelink but no $(LOCALE)
# sitelink => no $(LOCALE) documents can ever label them, so there is no train
# rule; mllm is a lexical matcher and needs no training. Reload manually if the
# future ensemble opts for a  doc-hungry backend.
$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-uncovered-%-$(LOCALE)/subjects.ttl: $(OUT_VOCAB)/uncovered/uncovered-%.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-class-%-$(LOCALE)/subjects.ttl: $(OUT_VOCAB)/class/%.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-occupation-%-$(LOCALE)/subjects.ttl: $(OUT_VOCAB)/occupation/%.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

# Combined class/occupation/all vocabularies: cat-ed from the per-group .nt
# files into working.nosync (temporary) and loaded under the ensemble vocab ids
# NB: .SECONDARY keeps the cat-ed files from being deleted between builds
$(WORK_DIR)/vocab-class.nt: $(patsubst $(ROOT_DIR)/class/%.tsv,$(OUT_VOCAB)/class/%.nt,$(CLASS_FILES)) | $(WORK_DIR)
	cat $^ > $@

$(WORK_DIR)/vocab-occupation.nt: $(patsubst $(ROOT_DIR)/occupation/%.tsv,$(OUT_VOCAB)/occupation/%.nt,$(OCCUPATION_FILES)) | $(WORK_DIR)
	cat $^ > $@

$(WORK_DIR)/vocab-all.nt: $(OUT_VOCAB)/core.nt $(WORK_DIR)/vocab-class.nt $(WORK_DIR)/vocab-occupation.nt
	cat $^ > $@

$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-class-$(LOCALE)/subjects.ttl: $(WORK_DIR)/vocab-class.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-occupation-$(LOCALE)/subjects.ttl: $(WORK_DIR)/vocab-occupation.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

$(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-all-$(LOCALE)/subjects.ttl: $(WORK_DIR)/vocab-all.nt | $(ANNIF_PROJECTS)
	$(call annif_load)

# Trained projects: $(ANNIF_MODELS)/<project_id>/ (model files written by Annif)
# NB: these depend on the .stamp targets (not the -train/-eval/-test.jsonl
# files): the split recipe writes those as side effects, and depending on the
# stamps directly avoids spurious retrains (a no-op recipe marking the jsonl
# "remade" would retrain on every run)
$(ANNIF_MODELS)/wikicore_$(LOCALE)_$(BACKEND)_core/$(ANNIF_STAMP): $(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-core-$(LOCALE)/subjects.ttl $(OUT_FULLTEXT)/core.stamp | $(ANNIF_PROJECTS)
	$(call annif_train,$(OUT_FULLTEXT)/core-train.jsonl)

$(ANNIF_MODELS)/wikicore_$(LOCALE)_$(BACKEND)_class_%/$(ANNIF_STAMP): $(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-class-%-$(LOCALE)/subjects.ttl $(OUT_FULLTEXT)/class/%.stamp | $(ANNIF_PROJECTS)
	$(call annif_train,$(OUT_FULLTEXT)/class/$*-train.jsonl)

$(ANNIF_MODELS)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%/$(ANNIF_STAMP): $(ANNIF_VOCABS)/wikicore-$(RUN_DATE)-occupation-%-$(LOCALE)/subjects.ttl $(OUT_FULLTEXT)/occupation/%.stamp | $(ANNIF_PROJECTS)
	$(call annif_train,$(OUT_FULLTEXT)/occupation/$*-train.jsonl)

# Evaluated projects: $(ANNIF_EVAL)/<project_id>.json
$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_core.json: $(OUT_FULLTEXT)/core.stamp | $(ANNIF_EVAL)
	$(call annif_eval)

$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_class_%.json: $(OUT_FULLTEXT)/class/%.stamp | $(ANNIF_EVAL)
	$(call annif_eval)

$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.json: $(OUT_FULLTEXT)/occupation/%.stamp | $(ANNIF_EVAL)
	$(call annif_eval)

# Optimized projects: $(ANNIF_EVAL)/<project_id>.tsv
$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_core.tsv: $(OUT_FULLTEXT)/core.stamp | $(ANNIF_EVAL)
	$(call annif_optimize)

$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_class_%.tsv: $(OUT_FULLTEXT)/class/%.stamp | $(ANNIF_EVAL)
	$(call annif_optimize)

$(ANNIF_EVAL)/wikicore_$(LOCALE)_$(BACKEND)_occupation_%.tsv: $(OUT_FULLTEXT)/occupation/%.stamp | $(ANNIF_EVAL)
	$(call annif_optimize)

$(WORK_DIR) $(WORK_DIR)/class $(WORK_DIR)/occupation $(WORK_DIR)/uncovered \
$(WORK_CORPUS) $(WORK_FULLTEXT) $(WORK_FULLTEXT)/class $(WORK_FULLTEXT)/occupation \
$(OUT_DIR) $(OUT_VOCAB) $(OUT_VOCAB)/class $(OUT_VOCAB)/uncovered \
$(OUT_FULLTEXT) $(OUT_FULLTEXT)/class $(OUT_FULLTEXT)/occupation \
$(ANNIF_PROJECTS) $(ANNIF_VOCABS) $(ANNIF_EVAL):
	mkdir -p $@
