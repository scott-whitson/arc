;;; test-arc-migration.el --- schema migrations land and stay idempotent -*- lexical-binding: t; -*-
(require 'ert)
(defvar am-root (expand-file-name ".." (file-name-directory
                                        (or load-file-name buffer-file-name))))
(add-to-list 'load-path am-root)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'arc-test-vec0)
(arc-test-ensure-vec0-or-skip!)
(require 'arc)
(require 'arc-test-helpers)

(ert-deftest am-adds-tags-column-to-a-v1-database ()
  "A database created before Task 2 must gain `tags' without losing rows."
  (arc-test-with-temp-db
   ;; Build a v1-shaped sources table by hand, then let arc open it.
   (let ((db (arc-db)))
     (sqlite-execute db "DROP TABLE IF EXISTS sources;")
     (sqlite-execute db "CREATE TABLE sources (
  id INTEGER PRIMARY KEY, kind TEXT NOT NULL, path TEXT, org_id TEXT,
  option_name TEXT, info_node TEXT, hash TEXT, mtime INTEGER, indexed_at INTEGER);")
     (sqlite-execute db "INSERT INTO sources (kind, path) VALUES ('file', '/tmp/pre-existing.txt');")
     (sqlite-execute db "PRAGMA user_version = 1;")
     (should-not (arc--column-exists-p db "sources" "tags"))
     (arc--migrate-db db)
     (should (arc--column-exists-p db "sources" "tags"))
     (should (= 1 (caar (sqlite-select db "SELECT count(*) FROM sources;"))))
     ;; The constant, not a literal: a migration lands with its own test,
     ;; and pinning the number here means every future one also fails a
     ;; test about tags, which reads like an unrelated regression.
     (should (= arc-db-schema-version
                (caar (sqlite-select db "PRAGMA user_version;")))))))

(ert-deftest am-a-v4-database-records-the-width-its-vectors-have ()
  "A v4 database has vectors and no record of their embedder.  The migration
takes the configured model and the width the table was created at -- not
`arc-embedding-size', which may already name the next model."
  (arc-test-with-temp-db
   (let ((db (arc-db)))
     (sqlite-execute db "DROP TABLE embedder;")
     (sqlite-execute db "DROP TABLE data_embeddings;")
     (sqlite-execute db "CREATE VIRTUAL TABLE data_embeddings USING vec0(embedding float[4]);")
     (sqlite-execute db "PRAGMA user_version = 4;")
     (arc--migrate-db db)
     (should (equal (list (arc-embedder-model) 4) (arc-stored-embedder)))
     (should (= arc-db-schema-version
                (caar (sqlite-select db "PRAGMA user_version;"))))
     ;; Idempotent: a second open does not overwrite the record.
     (let ((arc-embedding-size 9)) (arc--migrate-db db))
     (should (equal 4 (nth 1 (arc-stored-embedder)))))))

(ert-deftest am-a-v5-database-gains-the-sessions-table ()
  (arc-test-with-temp-db
   (let ((db (arc-db)))
     (sqlite-execute db "DROP TABLE sessions;")
     (sqlite-execute db "PRAGMA user_version = 5;")
     (should-not (sqlite-select db "SELECT name FROM sqlite_master WHERE name = 'sessions';"))
     (arc--migrate-db db)
     (should (equal '("id" "backend" "backend_id" "project" "title" "status" "created" "updated")
                    (mapcar (lambda (row) (nth 1 row))
                            (sqlite-select db "PRAGMA table_info(sessions);"))))
     (should (= arc-db-schema-version
                (caar (sqlite-select db "PRAGMA user_version;"))))
     ;; Idempotent: a second run keeps the rows.
     (sqlite-execute db "INSERT INTO sessions (id) VALUES ('s1');")
     (arc--migrate-db db)
     (should (= 1 (caar (sqlite-select db "SELECT count(*) FROM sessions;")))))))

(ert-deftest am-migration-is-idempotent ()
  (arc-test-with-temp-db
   (let ((db (arc-db)))
     (arc--migrate-db db)
     (arc--migrate-db db)
     (should (arc--column-exists-p db "sources" "tags")))))

(provide 'test-arc-migration)
;;; test-arc-migration.el ends here
