%%% @doc Minimal libsodium Ristretto255 NIF wrapper.
%%%
%%% enacl 1.x does not expose the crypto_core_ristretto255_* functions, so we
%%% ship our own NIF (apps/cbcl_router/c_src/cbcl_ristretto.c). This module
%%% is the Erlang facade and is consumed by cbcl-crypto-spake2.
%%%
%%% Functions all return 32-byte binaries on success or raise badarg on
%%% malformed input. Group operations may also return {error, Reason} when
%%% libsodium reports an out-of-group input (e.g. all-zero point).
-module(cbcl_ristretto).

-on_load(init/0).

-export([from_hash/1,
         scalar_reduce/1,
         scalarmult/2,
         scalarmult_base/1,
         add/2,
         sub/2]).

init() ->
    PrivDir =
        case code:priv_dir(cbcl_router) of
            {error, _} ->
                EbinDir = filename:dirname(code:which(?MODULE)),
                filename:join(filename:dirname(EbinDir), "priv");
            P -> P
        end,
    erlang:load_nif(filename:join(PrivDir, "cbcl_ristretto"), 0).

from_hash(_Uniform64)        -> erlang:nif_error(nif_not_loaded).
scalar_reduce(_Uniform64)    -> erlang:nif_error(nif_not_loaded).
scalarmult(_Scalar, _Point)  -> erlang:nif_error(nif_not_loaded).
scalarmult_base(_Scalar)     -> erlang:nif_error(nif_not_loaded).
add(_P, _Q)                  -> erlang:nif_error(nif_not_loaded).
sub(_P, _Q)                  -> erlang:nif_error(nif_not_loaded).
