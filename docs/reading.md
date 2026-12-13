# Reading data

The homepage reading section uses `site/_data/goodreads_books.yml`. This file
is generated; do not edit it by hand.

Set the repository Actions variable `GOODREADS_USER_ID` to the numeric ID from
the public Goodreads profile URL. The daily workflow also supports manual
dispatch. It uses the public Goodreads bookshelf widgets, without signing in.
For a local check after installing the bundle, run:

```shell
bundle exec ruby scripts/sync_goodreads.rb --user-id ID --output /tmp/books.yml
```

The sync requests 30 books per shelf using distinct widget IDs to avoid
cached responses crossing shelves. It lists `currently-reading` first (newest
added first), then `read` (most recently read first), keeping the first 12
distinct book IDs. Widgets omit reading dates, so the generated records do
too. The cover filename supplies the book ID used to link local reviews.
Widget links themselves contain review IDs.

Goodreads can change its widget markup. On failure, check the shelf named
in the workflow log. Both widgets must match the requested account and shelf.
An empty current shelf is valid, but an empty read shelf, missing metadata,
or an unrecognized cover URL stops the sync and preserves the previous file.

## Reviews

To associate a full review, publish an ordinary post with the same string ID:

```yaml
---
title: My review
goodreads_id: "123456"
---
```

## CSV fallback

If the widgets stop working, export the library CSV from Goodreads, then run:

```shell
bundle exec ruby scripts/sync_goodreads.rb --csv goodreads_library_export.csv
```

The import combines both shelves by activity date, using Date Read for
finished books when available and Date Added otherwise. The next successful
widget sync restores the shelf-based order and replaces imported dates. A CSV
does not contain cover URLs, so imported records use the site's neutral cover
placeholder. Review the generated diff and commit only
`site/_data/goodreads_books.yml`.
