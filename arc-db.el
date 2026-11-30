;;; arc-db.el --- arc schema and source rows -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Scott Whitson
;; SPDX-License-Identifier: GPL-3.0-or-later
;;; Commentary:
;; The `sources' table is arc's departure from upstream ELISA: every chunk
;; points at a row that knows precisely where it came from, which is what
;; makes a jumpable citation possible.
;;; Code:

(require 'sqlite)
(require 'cl-lib)
(require 'xdg)
(require 'json)
(require 'seq)

;; The defcustom default-value forms below construct llm-ollama structs
;; unconditionally at file-load time (defcustom evaluates its default
;; value on load, not lazily on first access), so this require is not
;; optional and is not merely a byte-compiler courtesy -- promoting it
;; to a real top-level form gives the byte-compiler's existing
;; special-case for top-level `require' something to resolve
;; `make-llm-ollama' against, with identical runtime behavior.
(require 'llm-ollama)
;; Before any defcustom in arc: `arc-config-load' runs when this loads and
;; binds the variables the operator's config file sets, which the
;; defcustoms here and in `arc-scope' and `arc-index' then keep.  Every
;; arc module that defines one of those variables requires this file
;; first, so this one require covers every entry point.
(require 'arc-config)

;; Declared here so `arc-close-db' can clear them: `arc-index.el' owns
;; these caches, but this file loads first and a closed connection must
;; not leave a report behind (see `arc-close-db').
(defvar arc-index--stats-cache)
(defvar arc--freshness-cache)

(defcustom arc-embeddings-provider (make-llm-ollama
				     :embedding-model "nomic-embed-text")
  "Embeddings provider to generate embeddings."
  :type '(sexp :validate llm-standard-provider-p)
  :group 'arc)

(defcustom arc-db-directory (file-truename
			       (file-name-concat
				user-emacs-directory "arc"))
  "Directory for arc database."
  :type 'directory
  :group 'arc)

(defcustom arc-session-directory (expand-file-name "arc/sessions" (xdg-data-home))
  "Directory holding one markdown transcript per session, named ID.md.
It is created on the first save.  The `sessions' collection indexes it.
It is defined here, beside the other storage locations, so the index can
name it without loading the session layer."
  :type 'directory
  :group 'arc)

(defcustom arc-embedding-size 768
  "Dimension of the embedding vectors arc stores.
Must match the embedding model.  nomic-embed-text is 768.  Changing
this to a different model's dimension is not a matter of reindexing:
`data_embeddings' is a vec0 table created at a fixed width, and
`CREATE VIRTUAL TABLE IF NOT EXISTS' never re-creates it, so the old
table rejects the new vectors.  Set this to the model's dimension and
run `arc-recalculate-embeddings', which re-embeds every chunk and swaps
in a table at this width.  Until it has, queries are refused: see
`arc-check-embedder'."
  :type 'integer :group 'arc)

(defcustom arc-sqlite-vec-path (getenv "ARC_VEC0_PATH")
  "Path to the sqlite-vec (vec0) loadable extension.
Defaults to the ARC_VEC0_PATH environment variable (set by Nix)."
  :type '(choice (const nil) file)
  :group 'arc)

(defvar arc--db nil
  "Live sqlite connection, or nil before first use.")

(defvar arc-db-read-only nil
  "Non-nil to open the database read-only and skip schema initialisation.
For a process that must not be able to write the index at all -- the
loop's score gate, which loads a candidate's code.  The schema is then
whatever the writer left; nothing is created or migrated.")

(defun arc-data-embeddings-create-table-sql ()
  "Generate sql for creating the vec0 embeddings table."
  (format "CREATE VIRTUAL TABLE IF NOT EXISTS data_embeddings USING vec0(embedding float[%d]);"
	  arc-embedding-size))

(defun arc-data-fts-create-table-sql ()
  "Generate sql for create full text search table."
  "CREATE VIRTUAL TABLE IF NOT EXISTS data_fts USING FTS5(data);")

(defun arc-collections-create-table-sql ()
  "Generate sql for create collections table."
  "CREATE TABLE IF NOT EXISTS collections (id INTEGER PRIMARY KEY, name TEXT UNIQUE, provenance TEXT);")

(defun arc-collection-provenance (name)
  "Return the recorded provenance of collection NAME, or nil."
  (caar (sqlite-select (arc-db)
                       (format "SELECT provenance FROM collections WHERE name = %s;"
                               (arc--sql-quote name)))))

(defun arc-set-collection-provenance (name value)
  "Record VALUE as collection NAME's provenance."
  (sqlite-execute (arc-db)
                  (format "UPDATE collections SET provenance = %s WHERE name = %s;"
                          (arc--sql-quote value) (arc--sql-quote name))))

(defun arc-kinds-create-table-sql ()
  "Generate sql for create kinds table."
  "CREATE TABLE IF NOT EXISTS kinds (name TEXT UNIQUE);")

(defconst arc-kind-list '("file" "info" "org-node" "nix-option" "hm-option")
  "The source kinds arc understands, in schema order.")

(defun arc-kinds ()
  "Return the list of source kinds arc understands."
  arc-kind-list)

(defun arc-fill-kinds-sql ()
  "Generate sql for filling the kinds table."
  (format "INSERT INTO kinds (name) VALUES %s ON CONFLICT DO NOTHING;"
          (mapconcat (lambda (k) (format "('%s')" k)) arc-kind-list ", ")))

(defconst arc-db-schema-version 6
  "Current schema version.  Bump when adding a migration.
6 added `sessions': one row per agent session, so the list of sessions
survives Emacs.  The transcript is not stored here but in a markdown file
the indexer reads (see `arc-session-save'); the row is what lets Emacs
list sessions and resume one without parsing files.

5 added `embedder': the model name and width the stored vectors were
made with.  Without it nothing could tell a query embedded by one model
from vectors stored by another, and KNN between the two returns
confident nonsense rather than an error.  See `arc-check-embedder'.

4 added `mutations': the self-improvement loop's journal.  It is not
retrieval data, and it is deliberately in this database anyway -- WAL,
`arc--init-db' and the migration list already exist here, and one file is
the point of the exercise.  The table describes changes to arc rather than
documents arc indexes, which is why it is documented in arc-loop.el and in
docs/superpowers/specs/2026-11-28-self-improvement-loop-design.md rather
than in the README's data-model section.

3 added `collections.provenance': freshness for the kinds whose content
cannot change without an underlying store path or flake.lock changing.
Per-source hashing would be 37,780 hashes to learn one bit -- see
`arc-freshness-report'.
2 added `sources.tags' -- org tags, colon-delimited -- so a query can
be scoped to a tag without arc having to load org-roam's own database.")

(defun arc-db-schema-version ()
  "Return the schema version recorded in the open database."
  (caar (sqlite-select (arc-db) "PRAGMA user_version;")))

(defun arc-sources-create-table-sql ()
  "Generate sql for creating the sources table."
  "CREATE TABLE IF NOT EXISTS sources (
  id INTEGER PRIMARY KEY,
  kind TEXT NOT NULL,
  path TEXT,
  org_id TEXT,
  option_name TEXT,
  info_node TEXT,
  hash TEXT,
  mtime INTEGER,
  indexed_at INTEGER,
  tags TEXT
);")

(defun arc-sources-create-index-sql ()
  "Generate sql for the sources uniqueness index.
A source is identified by its kind plus whichever locator that kind
uses; COALESCE folds the unused columns to a constant so one index
covers all five kinds."
  "CREATE UNIQUE INDEX IF NOT EXISTS sources_identity
   ON sources (kind,
               COALESCE(path,''),
               COALESCE(org_id,''),
               COALESCE(option_name,''),
               COALESCE(info_node,''));")

(defun arc-data-create-table-sql ()
  "Generate sql for creating the data table."
  "CREATE TABLE IF NOT EXISTS data (
  id INTEGER PRIMARY KEY,
  source_id INTEGER REFERENCES sources(id) ON DELETE CASCADE,
  collection_id INTEGER REFERENCES collections(id),
  chunk TEXT,
  line_start INTEGER,
  line_end INTEGER,
  title TEXT
);")

(defun arc-mutations-create-table-sql ()
  "Generate sql for creating the mutations table.
The self-improvement loop's journal -- see `arc-loop-run'.  `diff' is
stored verbatim rather than referenced, because a rejected candidate is
never committed and its scratch copy is deleted; the journal is the only
survivor, and the only place that can answer what exactly was tried.
`eval_set_hash' and `corpus_generation' are per row, not per run: they
are what make two rows comparable, which is the whole property the table
exists to provide.  Lineage columns -- which trial produced which -- are
deliberately absent until there is a proposer to fill them, and arrive by
`arc--ensure-column' like every earlier migration."
  "CREATE TABLE IF NOT EXISTS mutations (
  id INTEGER PRIMARY KEY,
  created_at INTEGER NOT NULL,
  class TEXT NOT NULL,
  kind TEXT NOT NULL,
  target TEXT NOT NULL,
  diff TEXT NOT NULL,
  eval_set_hash TEXT NOT NULL,
  corpus_generation TEXT,
  static_gate TEXT,
  test_gate TEXT,
  objective_before TEXT,
  objective_after TEXT,
  dev_before REAL,
  dev_after REAL,
  status TEXT NOT NULL,
  note TEXT
);")

(defun arc--sql-quote (value)
  "Return VALUE as a SQL literal: a quoted string, or NULL when nil."
  (if (null value) "NULL" (format "'%s'" (arc-sqlite-escape (format "%s" value)))))

(defun arc-source-tags-string (tags)
  "Render TAGS, a list of strings, as org's own colon-delimited form.
`(\"emacs\" \"nix\")' becomes \":emacs:nix:\".  The leading and trailing
colons matter: they are what let `:nix:' match as a substring without
also matching a tag merely ending in `nix'.  Returns nil for no tags,
so the column stays NULL rather than holding a meaningless \"::\"."
  (when tags (concat ":" (string-join tags ":") ":")))

(defun arc-source-tags-parse (string)
  "Inverse of `arc-source-tags-string'.  Return a list of tag strings."
  (and string (split-string string ":" t)))

(defun arc--column-exists-p (db table column)
  "Return non-nil when TABLE in DB has a column named COLUMN."
  (seq-some (lambda (row) (equal (nth 1 row) column))
            (sqlite-select db (format "PRAGMA table_info(%s);" table))))

(defun arc--ensure-column (db table column ddl-type)
  "Add COLUMN of DDL-TYPE to TABLE in DB unless it is already there.
Return non-nil when the column was added.  Checking the actual table
shape rather than trusting `user_version' makes this idempotent and
survivable: a database left half-migrated by an interrupted run is
repaired on the next open rather than skipped over because its version
number claims otherwise."
  (unless (arc--column-exists-p db table column)
    (sqlite-execute db (format "ALTER TABLE %s ADD COLUMN %s %s;" table column ddl-type))
    t))

(defun arc--migrate-db (db)
  "Bring DB's schema up to `arc-db-schema-version'.
Idempotent: safe to run on a fresh database, on a current one, and on
one interrupted midway through an earlier migration."
  (arc--ensure-column db "sources" "tags" "TEXT")
  (arc--ensure-column db "collections" "provenance" "TEXT")
  ;; A database from before version 5 has vectors and no record of who made
  ;; them.  The configured model is the only candidate, and the width is read
  ;; from the table itself, so a stored width can never claim more than the
  ;; vectors have.  Refusing every query until a full re-embed would be safer
  ;; in principle and an outage in practice.
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS embedder (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  model TEXT NOT NULL,
  dimension INTEGER NOT NULL
);")
  (unless (sqlite-select db "SELECT 1 FROM embedder;")
    (arc--record-embedder db (or (arc--embeddings-table-width db) arc-embedding-size)))
  ;; Version 6.  A new table needs no shape check beyond IF NOT EXISTS.
  (sqlite-execute db "CREATE TABLE IF NOT EXISTS sessions (
  id TEXT PRIMARY KEY,
  backend TEXT,
  backend_id TEXT,
  project TEXT,
  title TEXT,
  status TEXT,
  created REAL,
  updated REAL
);")
  (sqlite-execute db (format "PRAGMA user_version = %d;" arc-db-schema-version)))

(defun arc-embedder-model (&optional provider)
  "The embedding model name of PROVIDER, default `arc-embeddings-provider'.
Read from the provider's `embedding-model' slot, which every `llm' provider
that embeds has; anything else is named by its type, which still changes
when the provider does."
  (let ((p (or provider arc-embeddings-provider)))
    (format "%s" (or (ignore-errors (cl-struct-slot-value (type-of p) 'embedding-model p))
                     (type-of p)))))

(defun arc--embeddings-table-width (db)
  "The width `data_embeddings' in DB was created with, or nil."
  (let ((sql (caar (sqlite-select
                    db "SELECT sql FROM sqlite_master WHERE name = 'data_embeddings';"))))
    (and sql (string-match "float\\[\\([0-9]+\\)\\]" sql)
         (string-to-number (match-string 1 sql)))))

(defun arc--record-embedder (db dimension)
  "Record the configured embedder, at DIMENSION, as DB's stored one."
  (sqlite-execute db (format "INSERT OR REPLACE INTO embedder (id, model, dimension)
                              VALUES (1, %s, %d);"
                             (arc--sql-quote (arc-embedder-model)) dimension)))

(defun arc-stored-embedder ()
  "The embedder the stored vectors were made with, as (MODEL DIMENSION)."
  (car (sqlite-select (arc-db) "SELECT model, dimension FROM embedder;")))

(defun arc-check-embedder ()
  "Signal unless the configured embedder is the one the vectors were made with.
Called before a query is embedded.  A query vector from one model compared
against stored vectors from another is not an error to sqlite-vec when the
widths agree, and when they do not the error names a width, not the cause."
  (pcase-let ((`(,model ,dimension) (arc-stored-embedder)))
    (unless (and (equal model (arc-embedder-model))
                 (eql dimension arc-embedding-size))
      (user-error "arc: the index was embedded with %s (%s dims) but the configured \
embedder is %s (%d dims); run `arc-recalculate-embeddings'"
                  model dimension (arc-embedder-model) arc-embedding-size))))

(defun arc-source-upsert (plist)
  "Insert or update the source described by PLIST.  Return its id.
PLIST keys: :kind (required), :path, :org-id, :option-name, :info-node,
:hash, :mtime."
  (let ((kind (or (plist-get plist :kind) (error "arc: source needs a :kind"))))
    (unless (member kind arc-kind-list)
      (error "arc: unknown source kind %S" kind))
    (sqlite-execute
     (arc-db)
     (format "INSERT INTO sources (kind, path, org_id, option_name, info_node, hash, mtime, indexed_at, tags)
              VALUES (%s, %s, %s, %s, %s, %s, %s, %d, %s)
              ON CONFLICT (kind, COALESCE(path,''), COALESCE(org_id,''),
                           COALESCE(option_name,''), COALESCE(info_node,''))
              DO UPDATE SET hash = excluded.hash,
                            mtime = excluded.mtime,
                            indexed_at = excluded.indexed_at,
                            tags = excluded.tags;"
             (arc--sql-quote kind)
             (arc--sql-quote (plist-get plist :path))
             (arc--sql-quote (plist-get plist :org-id))
             (arc--sql-quote (plist-get plist :option-name))
             (arc--sql-quote (plist-get plist :info-node))
             (arc--sql-quote (plist-get plist :hash))
             (or (plist-get plist :mtime) "NULL")
             (truncate (float-time))
             (arc--sql-quote (arc-source-tags-string (plist-get plist :tags)))))
    (caar (sqlite-select
           (arc-db)
           (format "SELECT id FROM sources WHERE kind = %s
                    AND COALESCE(path,'') = COALESCE(%s,'')
                    AND COALESCE(org_id,'') = COALESCE(%s,'')
                    AND COALESCE(option_name,'') = COALESCE(%s,'')
                    AND COALESCE(info_node,'') = COALESCE(%s,'');"
                   (arc--sql-quote kind)
                   (arc--sql-quote (plist-get plist :path))
                   (arc--sql-quote (plist-get plist :org-id))
                   (arc--sql-quote (plist-get plist :option-name))
                   (arc--sql-quote (plist-get plist :info-node)))))))

(defun arc--source-row-to-plist (row)
  "Convert a sources ROW to a plist."
  (when row
    (list :id (nth 0 row) :kind (nth 1 row) :path (nth 2 row)
          :org-id (nth 3 row) :option-name (nth 4 row)
          :info-node (nth 5 row) :hash (nth 6 row) :mtime (nth 7 row)
          :tags (arc-source-tags-parse (nth 8 row)))))

(defun arc-source-get (id)
  "Return the source with ID as a plist, or nil."
  (arc--source-row-to-plist
   (car (sqlite-select
         (arc-db)
         (format "SELECT id, kind, path, org_id, option_name, info_node, hash, mtime, tags
                  FROM sources WHERE id = %d;" id)))))

(defun arc-source-by-path (path)
  "Return the file source for PATH as a plist, or nil."
  (arc--source-row-to-plist
   (car (sqlite-select
         (arc-db)
         (format "SELECT id, kind, path, org_id, option_name, info_node, hash, mtime, tags
                  FROM sources WHERE kind = 'file' AND path = %s;"
                 (arc--sql-quote path))))))

(defun arc--delete-data-for-source (sid)
  "Delete every `data' row for source SID, plus its data_embeddings and
data_fts rows.  data_embeddings and data_fts are virtual tables: they
carry no foreign key, so ON DELETE CASCADE never reaches them, and
their rows must be deleted explicitly by rowid before `data' itself is
deleted -- otherwise reindexing (or removing a source) accumulates
orphan vectors and orphan FTS rows forever, silently corrupting
retrieval."
  (let ((ids (flatten-tree
              (sqlite-select (arc-db) (format "SELECT id FROM data WHERE source_id = %d;" sid)))))
    (when ids
      (let ((idlist (arc-sqlite-format-int-list ids)))
        (sqlite-execute (arc-db) (format "DELETE FROM data_embeddings WHERE rowid IN %s;" idlist))
        (sqlite-execute (arc-db) (format "DELETE FROM data_fts WHERE rowid IN %s;" idlist)))))
  (sqlite-execute (arc-db) (format "DELETE FROM data WHERE source_id = %d;" sid)))

(defun arc-source-delete (id)
  "Delete the source with ID and every chunk, embedding and FTS row that
belongs to it."
  (arc--delete-data-for-source id)
  (sqlite-execute (arc-db) (format "DELETE FROM sources WHERE id = %d;" id))
  nil)

(defun arc--init-db (db)
  "Initialize the arc DB.
A missing or nonexistent `arc-sqlite-vec-path' is a hard error, not a
warning: opening the database without loading vec0 used to silently
skip every CREATE TABLE, so the db \"opened\" successfully but every
table was missing -- the failure only surfaced much later as a
confusing \"no such table: collections\" far from its real cause.
Signal here instead, naming both the variable and the path it tried."
  (unless (and arc-sqlite-vec-path (file-exists-p arc-sqlite-vec-path))
    (error "arc: `arc-sqlite-vec-path' (or ARC_VEC0_PATH) does not point to an existing \
sqlite-vec vec0 extension: %S" arc-sqlite-vec-path))
  (unless arc-db-read-only (sqlite-pragma db "journal_mode=WAL"))
  (sqlite-pragma db "foreign_keys=ON")
  ;; Without it a second process -- the async reindex child, a gate's batch
  ;; Emacs, a test run -- gets `database is locked' the instant a writer holds
  ;; the lock, rather than waiting the few milliseconds a commit takes.
  (sqlite-pragma db "busy_timeout=5000")
  (unless (sqlite-load-extension db arc-sqlite-vec-path)
    ;; `sqlite-load-extension's return value is the *only* place this
    ;; failure surfaces.  It never signals for a file that exists, is on
    ;; Emacs's own basename allow-list, and dlopens cleanly, but does not
    ;; actually register a `vec0' module -- e.g. a real vec0.so copied to
    ;; a wrong-but-allow-listed name such as `rtree.so' or
    ;; `libsqlite3_mod_vec0.so', or an unrelated library (zlib, say)
    ;; copied to a file literally named `vec0.so'.  Left unchecked, that
    ;; keeps `arc--init-db' running for five more statements before it
    ;; fails at `CREATE VIRTUAL TABLE ... USING vec0' with a confusing
    ;; `(sqlite-error "no such module: vec0")' far from its real cause.
    ;; Catch it here instead, naming the path and the likely cause.
    (error "arc: `sqlite-load-extension' returned nil loading `arc-sqlite-vec-path' \
(%S) -- the file exists and its name passed Emacs's allow-list, but it does \
not actually provide a working vec0 module (wrong basename for its real \
entry point, or not a sqlite-vec build at all); keep the file named \
exactly `vec0.so' (or your platform's loadable-module suffix)"
           arc-sqlite-vec-path))
  (unless arc-db-read-only
    (sqlite-execute db (arc-collections-create-table-sql))
    (sqlite-execute db (arc-kinds-create-table-sql))
    (sqlite-execute db (arc-fill-kinds-sql))
    (sqlite-execute db (arc-sources-create-table-sql))
    (sqlite-execute db (arc-sources-create-index-sql))
    (sqlite-execute db (arc-data-create-table-sql))
    (sqlite-execute db (arc-mutations-create-table-sql))
    (sqlite-execute db (arc-data-embeddings-create-table-sql))
    (sqlite-execute db (arc-data-fts-create-table-sql))
    (arc--migrate-db db)))

(defun arc-db ()
  "Return the arc database connection, opening and initializing it if needed.
If initialization signals (a bad `arc-sqlite-vec-path', for instance),
the half-open handle is closed and `arc--db' is left nil rather than
holding a broken connection -- a caller who fixes the misconfiguration
and calls `arc-db' again must get a fresh, fully-initialized database,
not a table-less one silently reused from a failed first attempt."
  (unless (and arc--db (sqlitep arc--db))
    (let* ((file (file-name-concat arc-db-directory "arc.sqlite"))
           ;; `sqlite-open' takes READONLY from Emacs 31.  Emacs 30 has no
           ;; way to ask (a `file:...?mode=ro' URI is mangled by its
           ;; `expand-file-name'), so there the handle is read-only only when
           ;; the file system makes it so -- as the loop's sandbox does.
           (db (if arc-db-read-only
                   (apply #'sqlite-open file
                          (and (>= (cdr (func-arity 'sqlite-open)) 2) '(t)))
                 (make-directory arc-db-directory t)
                 (sqlite-open file))))
      (condition-case err
          (progn (arc--init-db db)
                 (setq arc--db db))
        (error (sqlite-close db)
               (signal (car err) (cdr err))))))
  arc--db)

(defun arc-close-db ()
  "Close the arc database connection, if open.
Also drops the stats and freshness caches.  Both are keyed by the write
generation, which a reopen does not move, so serving them after the
connection is gone would report the previous database's `:kinds' and
`:freshness' beside live `:chunks'/`:sources' counts -- an internally
inconsistent report for up to the cache TTL."
  (interactive)
  (when (and arc--db (sqlitep arc--db))
    (sqlite-close arc--db))
  (setq arc--db nil)
  (setq arc-index--stats-cache nil)
  (setq arc--freshness-cache nil))

(defun arc--unit-vector (data)
  "Return DATA, a sequence of numbers, scaled to unit length.
DATA comes back as it is when it already has unit length, to within
float32 rounding, or is all zeros, which has no direction to keep."
  (let ((norm (sqrt (seq-reduce (lambda (acc x) (+ acc (* x x))) data 0.0))))
    (if (or (zerop norm) (< (abs (- norm 1.0)) 1e-6))
        data
      (cl-map 'vector (lambda (x) (/ x norm)) data))))

(defun arc-vector-to-sqlite (data)
  "Convert DATA to sqlite vector representation, scaled to unit length.
Every vector arc stores and every vector it queries with passes through
here, and the two vector paths measure distance differently: the KNN
operator orders by vec0's column metric, L2, while brute force orders
by `vec_distance_cosine'.  On unit vectors those orderings are the same
-- squared L2 distance is exactly twice cosine distance -- and on
anything else they are not, so a scope crossing
`arc-scope-bruteforce-max' would change which chunks rank first.
Normalising here makes that impossible rather than true by luck.

It was true by luck: Ollama's /api/embed returns unit vectors for
`nomic-embed-text', and every stored vector measured unit length, but
its older /api/embeddings returns the same model's vectors unscaled
(norm about 23), and nothing about another provider promises either.
A stored vector already of unit length is passed through untouched, so
this re-embeds nothing."
  (format "vec_f32('%s')" (json-encode (arc--unit-vector data))))

(defun arc-sqlite-escape (string)
  "Escape single quotes in STRING for sqlite.
SQL string literals have exactly one escape rule: a single quote is
doubled.  Backslash is an ordinary character to SQLite -- it is NOT an
escape introducer -- so mapping `\\=\\' to `\\=\\\\' here used to
corrupt every backslash a stored chunk contained (46 live chunks did,
quoting shell or elisp) by literally doubling it in the text that
comes back out.  A literal NUL byte is still mapped to a newline: it
cannot survive as a C string inside the SQL text this function's
caller builds by interpolation, backslash or not."
  (let ((reps '(("'" . "''")
                ("\0" . "\n"))))
    (replace-regexp-in-string
     (regexp-opt (mapcar #'car reps))
     (lambda (str) (alist-get str reps nil nil #'string=))
     string nil t)))

(defun arc-sqlite-format-int-list (ids)
  "Convert list of integer IDS list to sqlite list representation."
  (format
   "(%s)"
   (mapconcat (lambda (id) (format "%d" id)) ids ", ")))

(defun arc-sqlite-format-string-list (names)
  "Convert list of string NAMES list to sqlite list representation."
  (format
   "(%s)"
   (mapconcat (lambda (name)
		(format "'%s'"
			(arc-sqlite-escape name)))
              names ", ")))

(provide 'arc-db)
;;; arc-db.el ends here
