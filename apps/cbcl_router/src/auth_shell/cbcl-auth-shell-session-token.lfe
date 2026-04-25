;;;; Effectful shell: EdDSA JWT session tokens (NFR-007, CON-006).
;;;;
;;;; Issues compact JWS tokens (RFC 7515 / RFC 8037) signed by the router
;;;; Ed25519 private key. Claims: sub=agent_id, exp=now+TTL, jti=UUIDv4,
;;;; iat=now, iss="cbcl-router". TTL defaults to 3600 s (1 hour) and is
;;;; overridable via app env session_token_ttl_seconds.
;;;;
;;;; issue(AgentId) ->
;;;;   {ok, #{token => binary(), expires_at_ms => integer()}}
;;;;
;;;; verify(Token :: binary()) ->
;;;;   {ok, #{agent_id => binary(), exp => integer(), jti => binary(16)}}
;;;;   | {error, invalid_token}
;;;;   | {error, invalid_signature}
;;;;   | {error, expired}
;;;;   | {error, revoked}
;;;;
;;;; revoke_by_jti(Jti :: binary(16)) -> ok | {error, not_found}
;;;;
;;;; revoke_all_for_agent(AgentId) -> ok
;;;;
;;;; ETS table cbcl_auth_session_tokens: {Jti, AgentId, ExpiresAtMs, Status}
;;;; Status: active | revoked
;;;; A periodic sweeper prunes entries whose ExpiresAtMs < now_ms.
;;;; Tokens do not survive server restarts (ETS-only, by design).

(defmodule cbcl-auth-shell-session-token
  (behaviour gen_server)
  (export
    (start_link 0)
    (issue 1)
    (verify 1)
    (revoke_by_jti 1)
    (revoke_all_for_agent 1)
    (flush 0)
    (init 1)
    (handle_call 3)
    (handle_cast 2)
    (handle_info 2)
    (terminate 2)
    (code_change 3)))

;;; -----------------------------------------------------------------------
;;; Public API
;;; -----------------------------------------------------------------------

(defun start_link ()
  (gen_server:start_link
    (tuple 'local 'cbcl-auth-shell-session-token)
    (MODULE) '() '()))

(defun issue (agent-id)
  (gen_server:call 'cbcl-auth-shell-session-token
                   (tuple 'issue agent-id)))

(defun verify (token)
  (gen_server:call 'cbcl-auth-shell-session-token
                   (tuple 'verify token)))

(defun revoke_by_jti (jti)
  (gen_server:call 'cbcl-auth-shell-session-token
                   (tuple 'revoke_by_jti jti)))

(defun revoke_all_for_agent (agent-id)
  (gen_server:call 'cbcl-auth-shell-session-token
                   (tuple 'revoke_all_for_agent agent-id)))

;;; flush/0 — test helper: empties the token store
(defun flush ()
  (gen_server:call 'cbcl-auth-shell-session-token 'flush))

;;; -----------------------------------------------------------------------
;;; gen_server callbacks
;;; -----------------------------------------------------------------------

(defun init (_args)
  (ets:new 'cbcl_auth_session_tokens '(named_table set public))
  (erlang:send_after 60000 (self) 'sweep)
  (tuple 'ok (map)))

(defun handle_call (req _from state)
  (case req
    ((tuple 'issue agent-id)
     (tuple 'reply (do-issue agent-id) state))
    ((tuple 'verify token)
     (tuple 'reply (do-verify token) state))
    ((tuple 'revoke_by_jti jti)
     (tuple 'reply (do-revoke-by-jti jti) state))
    ((tuple 'revoke_all_for_agent agent-id)
     (do-revoke-all-for-agent agent-id)
     (tuple 'reply 'ok state))
    ('flush
     (ets:delete_all_objects 'cbcl_auth_session_tokens)
     (tuple 'reply 'ok state))))

(defun handle_cast (_msg state)
  (tuple 'noreply state))

(defun handle_info (info state)
  (case info
    ('sweep
     (do-sweep)
     (erlang:send_after 60000 (self) 'sweep)
     (tuple 'noreply state))
    (_
     (tuple 'noreply state))))

(defun terminate (_reason _state) 'ok)

(defun code_change (_old-vsn state _extra)
  (tuple 'ok state))

;;; -----------------------------------------------------------------------
;;; Token issuance
;;; -----------------------------------------------------------------------

(defun do-issue (agent-id)
  (let* ((ttl-secs     (get-ttl))
         (iat-unix     (cbcl-auth-shell-clock:now-unix))
         (exp-unix     (+ iat-unix ttl-secs))
         (exp-ms       (* exp-unix 1000))
         (jti-bytes    (gen-uuid-v4))
         (jti-str      (b64url-encode jti-bytes))
         (header-json  (jsx:encode (map #"alg" #"EdDSA"
                                        #"typ" #"JWT")))
         (payload-json (jsx:encode (map #"sub" agent-id
                                        #"exp" exp-unix
                                        #"jti" jti-str
                                        #"iat" iat-unix
                                        #"iss" #"cbcl-router")))
         (h-b64        (b64url-encode header-json))
         (p-b64        (b64url-encode payload-json))
         (signing-in   (erlang:iolist_to_binary (list h-b64 #"." p-b64)))
         (sig-bytes    (cbcl-auth-shell-router-keypair:sign signing-in))
         (s-b64        (b64url-encode sig-bytes))
         (token        (erlang:iolist_to_binary (list h-b64 #"." p-b64 #"." s-b64))))
    (ets:insert 'cbcl_auth_session_tokens
                (tuple jti-bytes agent-id exp-ms 'active))
    (tuple 'ok (map 'token token 'expires_at_ms exp-ms))))

;;; -----------------------------------------------------------------------
;;; Token verification
;;; -----------------------------------------------------------------------

(defun do-verify (token)
  (case (binary:split token #"." (list 'global))
    ((list h-b64 p-b64 s-b64)
     (verify-parts h-b64 p-b64 s-b64))
    (_
     (tuple 'error 'invalid_token))))

(defun verify-parts (h-b64 p-b64 s-b64)
  (case (safe-b64url-decode s-b64)
    ((tuple 'ok sig-bytes)
     (case (safe-b64url-decode p-b64)
       ((tuple 'ok payload-bytes)
        (case (safe-json-decode payload-bytes)
          ((tuple 'ok payload)
           (let* ((signing-in (erlang:iolist_to_binary (list h-b64 #"." p-b64)))
                  (pub-key    (cbcl-auth-shell-router-keypair:public-key))
                  (sig-valid  (cbcl-crypto-ed25519:verify pub-key signing-in sig-bytes)))
             (case sig-valid
               ('false (tuple 'error 'invalid_signature))
               ('true  (check-claims payload)))))
          ((tuple 'error _)
           (tuple 'error 'invalid_token))))
       ((tuple 'error _)
        (tuple 'error 'invalid_token))))
    ((tuple 'error _)
     (tuple 'error 'invalid_token))))

(defun check-claims (payload)
  (case (maps:find #"exp" payload)
    ((tuple 'ok exp-unix)
     (let ((now (cbcl-auth-shell-clock:now-unix)))
       (if (< exp-unix now)
         (tuple 'error 'expired)
         (case (maps:find #"jti" payload)
           ((tuple 'ok jti-str)
            (case (safe-b64url-decode jti-str)
              ((tuple 'ok jti-bytes)
               (check-revocation jti-bytes payload exp-unix))
              (_
               (tuple 'error 'invalid_token))))
           (_
            (tuple 'error 'invalid_token))))))
    (_
     (tuple 'error 'invalid_token))))

(defun check-revocation (jti-bytes payload exp-unix)
  (case (ets:lookup 'cbcl_auth_session_tokens jti-bytes)
    ((list (tuple _ _ _ 'revoked))
     (tuple 'error 'revoked))
    ((list (tuple _ agent-id _ 'active))
     (tuple 'ok (map 'agent_id agent-id
                     'exp      exp-unix
                     'jti      jti-bytes)))
    (_
     ;; JTI absent: server restarted and ETS was cleared, or forged token.
     (tuple 'error 'invalid_token))))

;;; -----------------------------------------------------------------------
;;; Revocation
;;; -----------------------------------------------------------------------

(defun do-revoke-by-jti (jti)
  (case (ets:lookup 'cbcl_auth_session_tokens jti)
    ((list (tuple _ agent-id exp-ms _))
     (ets:insert 'cbcl_auth_session_tokens
                 (tuple jti agent-id exp-ms 'revoked))
     'ok)
    (_
     (tuple 'error 'not_found))))

(defun do-revoke-all-for-agent (agent-id)
  (let ((entries (ets:match_object 'cbcl_auth_session_tokens
                                   (tuple '_ agent-id '_ '_))))
    (lists:foreach
      (lambda (entry)
        (case entry
          ((tuple jti _ exp-ms _)
           (ets:insert 'cbcl_auth_session_tokens
                       (tuple jti agent-id exp-ms 'revoked)))))
      entries)))

;;; -----------------------------------------------------------------------
;;; Sweeper: prunes expired entries (max token TTL boundary)
;;; -----------------------------------------------------------------------

(defun do-sweep ()
  (let ((now-ms (cbcl-auth-shell-clock:now-ms)))
    (lists:foreach
      (lambda (entry)
        (case entry
          ((tuple jti _ exp-ms _)
           (if (< exp-ms now-ms)
             (ets:delete 'cbcl_auth_session_tokens jti)
             'ok))))
      (ets:tab2list 'cbcl_auth_session_tokens))))

;;; -----------------------------------------------------------------------
;;; Helpers: UUID v4 generation
;;; -----------------------------------------------------------------------

(defun gen-uuid-v4 ()
  ;; RFC 4122 §4.4: byte 6 = version 4 (0100xxxx), byte 8 = variant 10 (10xxxxxx).
  (let* ((raw (cbcl-auth-shell-entropy:generate 16))
         (b6  (bor (band (binary:at raw 6) #x0f) #x40))
         (b8  (bor (band (binary:at raw 8) #x3f) #x80)))
    (erlang:iolist_to_binary
      (list (binary:part raw 0 6)
            (list b6)
            (binary:part raw 7 1)
            (list b8)
            (binary:part raw 9 7)))))

;;; -----------------------------------------------------------------------
;;; Helpers: base64url encoding / decoding (RFC 4648 §5, no padding)
;;; -----------------------------------------------------------------------

(defun b64url-encode (data)
  (let* ((b64     (base64:encode data))
         (no-eq   (binary:replace b64 #"=" #"" (list 'global)))
         (no-plus (binary:replace no-eq #"+" #"-" (list 'global)))
         (no-slsh (binary:replace no-plus #"/" #"_" (list 'global))))
    no-slsh))

(defun b64url-decode (b64url)
  (let* ((with-plus  (binary:replace b64url #"-" #"+" (list 'global)))
         (with-slash (binary:replace with-plus #"_" #"/" (list 'global)))
         (padded     (b64-pad with-slash)))
    (base64:decode padded)))

(defun safe-b64url-decode (b64url)
  (case (catch (b64url-decode b64url))
    ((tuple 'EXIT _)
     (tuple 'error 'invalid_base64))
    (result
     (tuple 'ok result))))

(defun b64-pad (b64)
  (case (rem (byte_size b64) 4)
    (0 b64)
    (2 (erlang:iolist_to_binary (list b64 #"==")))
    (3 (erlang:iolist_to_binary (list b64 #"=")))
    (_ b64)))

;;; -----------------------------------------------------------------------
;;; Helpers: safe JSON decoding
;;; -----------------------------------------------------------------------

(defun safe-json-decode (bytes)
  (case (catch (jsx:decode bytes (list 'return_maps)))
    ((tuple 'EXIT _)
     (tuple 'error 'invalid_json))
    (result
     (tuple 'ok result))))

;;; -----------------------------------------------------------------------
;;; Helpers: configuration
;;; -----------------------------------------------------------------------

(defun get-ttl ()
  (case (application:get_env 'cbcl_router 'session_token_ttl_seconds)
    ((tuple 'ok ttl) ttl)
    ('undefined 3600)))
