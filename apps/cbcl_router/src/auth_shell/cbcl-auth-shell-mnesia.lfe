;;;; Effectful shell: shared Mnesia bootstrap helper.
;;;;
;;;; ensure-disc-schema/0 must be called once before any disc_copies
;;;; table is created on this node. It:
;;;;   1. Stops mnesia (so create_schema can succeed).
;;;;   2. Creates a disc-backed schema on this node, ignoring already-exists.
;;;;   3. Starts mnesia.
;;;;   4. If the schema is ram-only on this node (left over from an older
;;;;      deployment that ran ram_copies), upgrades it to disc_copies.
;;;;
;;;; Idempotent and safe to call from every gen_server's init/1.
;;;; In a production release this should also be called from
;;;; cbcl-router-app:start/2 BEFORE the supervisor tree starts, so all
;;;; gen_servers start against a known-good schema.

(defmodule cbcl-auth-shell-mnesia
  (export
    (ensure-disc-schema 0)
    (ensure-disc-table 2)
    (storage-kind 0)))

;;; -------------------------------------------------------------------------
;;; storage-kind/0 — disc_copies for nodes with a proper name, ram_copies
;;; for the anonymous nonode@nohost (rebar3 eunit, ad-hoc erl shells).
;;; Mnesia refuses to create a disc-backed schema for nonode@nohost, so
;;; we fall back to ram for development/testing while still giving real
;;; deployments durable storage.
;;; -------------------------------------------------------------------------

(defun storage-kind ()
  (case (node)
    ('nonode@nohost 'ram_copies)
    (_              'disc_copies)))

;;; -------------------------------------------------------------------------
;;; ensure-disc-schema/0 — only effective on a real (named) node.
;;; -------------------------------------------------------------------------

(defun ensure-disc-schema ()
  (case (storage-kind)
    ('ram_copies
      ;; nonode@nohost — just start mnesia with the default ram schema.
      (catch (mnesia:start))
      'ok)
    ('disc_copies
      (catch (mnesia:stop))
      (case (mnesia:create_schema (list (node)))
        ('ok 'ok)
        ;; already_exists or any other recoverable state — the schema is
        ;; either there already or will be detected as broken at start time.
        (`#(error ,_) 'ok))
      (mnesia:start)
      (mnesia:wait_for_tables (list 'schema) 5000)
      ;; Upgrade a ram-only schema to disc if needed (for legacy nodes
      ;; that were started in a working dir without a Mnesia.X directory).
      (catch (mnesia:change_table_copy_type 'schema (node) 'disc_copies))
      'ok)))

;;; -------------------------------------------------------------------------
;;; ensure-disc-table/2 — create or upgrade a disc-backed table.
;;; -------------------------------------------------------------------------
;;; Name :: atom()
;;; Attrs :: [atom()]   record field names (record_name defaults to Name)

(defun ensure-disc-table (name attrs)
  (let ((kind (storage-kind)))
    (case (mnesia:create_table name
            (list (tuple 'attributes attrs)
                  (tuple kind (list (node)))))
      ((tuple 'atomic 'ok) 'ok)
      ((tuple 'aborted (tuple 'already_exists _))
        ;; If we're on a real node and the existing table is ram-only
        ;; (from a pre-fix deployment), upgrade in place.
        (case kind
          ('disc_copies
            (catch (mnesia:change_table_copy_type name (node) 'disc_copies)))
          (_ 'ok))
        'ok))))
