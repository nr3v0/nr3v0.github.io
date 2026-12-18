# nr3v0 blog

Source for <https://nr3v0.github.io>, built by GitHub Pages with Jekyll. The
layouts in `_layouts/`, `_includes/` and `assets/css/site.css` recreate the look
of the original revo.place Blogger theme (Awesome Inc.): the TECHNOVLOGS banner,
white post cards and a sidebar with search, archive and labels.

It brings together the posts from [Revo Place](https://www.revo.place/) and
[Revo Tech](https://therevoman.blogspot.com/). Migrated posts keep their original
Blogger URL paths (`/YYYY/MM/slug.html`), and each one links back to where it
first appeared (`original_url` in the front matter).

## Writing a new post

1. Create `_posts/YYYY-MM-DD-short-slug.md`:

   ```markdown
   ---
   title: "My new post"
   tags: [OpenShift, homelab]
   ---

   Post body in Markdown.
   ```

2. Put images in `assets/images/<short-slug>/` and reference them with
   `![alt text]({{ '/assets/images/<short-slug>/picture.png' | relative_url }})`.
3. Commit and push to `main`. GitHub Pages rebuilds the site in a minute or two.

Work in progress can go in `_drafts/` (no date in the filename). Drafts are not
published.

## Previewing locally

`make help` lists the targets. They run Jekyll in a Ruby container with the
same gems GitHub Pages uses, so nothing needs installing besides podman.

```sh
make build   # build into _site/ the way GitHub Pages does: no drafts, no future-dated posts
make serve   # http://localhost:4000, drafts included (PORT=4001 for another port)
make clean   # remove _site/ and the gem cache volume
```

A post dated later than the moment of the build is left out, by `make build`
and by GitHub Pages alike. If a new post does not show up, check its `date`.

With Ruby and its development headers installed, the same works without a
container: `bundle install`, then `bundle exec jekyll serve --drafts`.

## Importing a post written in another repo

Some posts are written next to the work they describe and copied here to be
published. The copy is repeatable, so the other repo stays the place to edit:

1. Create the post file with its front matter only (title, date, tags).
2. Fill or refresh the body:

   ```sh
   make import-post SRC=/path/to/post.md POST=_posts/YYYY-MM-DD-short-slug.md
   ```

   The front matter is kept. The source's leading `# Title` line and a date
   line such as `*December 2026*` under it are dropped, because the layout
   prints both. The rest is copied unchanged.
3. `make build`, then read the page in `_site/` before committing.

`import-post` stops if the source contains `{{` or `{%`: Jekyll would treat
them as Liquid. Wrap such text in `{% raw %}` and `{% endraw %}` in the source.

It also stops if a line inside running text begins with a number and a period,
for example a sentence wrapped so that `20. ` comes first on a line. Markdown
reads that as the start of a numbered list and the page shows `1.` in its
place. Re-wrap the line in the source. A real list item is numbered 1 or one
more than the item before it, and passes.

`make import-post ... FORCE=1` imports such a source anyway and prints the
lines as a warning. That is for looking at a draft while the source is still
being written. Do not publish a forced import: import again without `FORCE`
once the source is fixed.

When a post stops being written elsewhere and is edited here instead, add
`edited_here: true` to its front matter. `import-post` then refuses it, so an
old source cannot overwrite the newer text. For posts edited here,
`make check-posts` runs the same numbered-line check over `_posts/` and
`_drafts/`.

## Code blocks

Code is coloured by highlight.js in the browser, and only when the fence names
a language (` ```sh `, ` ```yaml `, ` ```text ` for none). kramdown's own
highlighter is switched off in `_config.yml`; with both on, every block was
coloured twice.
