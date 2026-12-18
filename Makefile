# Build, preview and import posts. `make help` lists the targets.
SHELL := bash
.DEFAULT_GOAL := help

RUBY_IMAGE    ?= docker.io/library/ruby:3.3
PORT          ?= 4000
BUNDLE_VOLUME ?= nr3v0-blog-bundle

# The gems live in a named volume so they are downloaded once, not per run.
RUN = podman run --rm -v "$(CURDIR)":/src:Z -v $(BUNDLE_VOLUME):/usr/local/bundle -w /src

.PHONY: help build serve import-post check-posts clean

help: ## List the targets
	@awk -F ':.*## ' '/^[a-zA-Z_-]+:.*## / { printf "  %-13s %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

build: ## Build the site into _site/ the way GitHub Pages does (no drafts, no future-dated posts)
	$(RUN) $(RUBY_IMAGE) bash -c 'bundle install --quiet && bundle exec jekyll build'

serve: ## Preview at http://localhost:4000 (PORT=), drafts included; Ctrl-C stops it
	$(RUN) -it -p $(PORT):4000 $(RUBY_IMAGE) bash -c 'bundle install --quiet && bundle exec jekyll serve --host 0.0.0.0 --drafts'

import-post: ## Replace the body of POST= with the Markdown file SRC=, keeping the post's front matter (FORCE=1: preview despite a list warning)
	@test -n "$(SRC)" -a -n "$(POST)" || { echo "usage: make import-post SRC=/path/to/post.md POST=_posts/YYYY-MM-DD-slug.md [FORCE=1]" >&2; exit 2; }
	FORCE="$(FORCE)" scripts/import-post.sh "$(SRC)" "$(POST)"

check-posts: ## Report lines in _posts/ and _drafts/ that Markdown would turn into a numbered list
	scripts/check-post.sh _posts/*.md $(wildcard _drafts/*.md)

clean: ## Remove the build output and the gem cache volume
	rm -rf _site .jekyll-cache .sass-cache
	-podman volume rm $(BUNDLE_VOLUME)
