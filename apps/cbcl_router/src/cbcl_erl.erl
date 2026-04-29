%% cbcl_erl: Erlang loader for the cbcl-erl NIF (cbcl-rs/crates/cbcl-erl).
%%
%% The BEAM module name is fixed by rustler::init!("cbcl_erl") in the
%% upstream crate; this file matches that name. The compiled NIF lives at
%% apps/cbcl_router/priv/libcbcl_erl.so, dropped there by
%% scripts/build-cbcl-erl.sh during the rebar3 pre_compile hook.
%%
%% NIF surface (per cbcl-rs SPEC-009 CON-001/CON-002):
%%   parse_message/1      :: binary() -> {ok, message()} | {error, binary()}
%%   parse_message_lax/1  :: binary() -> {ok, message()} | {error, binary()}
%%   verify_dialect/1     :: binary() -> ok | {error, binary()}
%%   versions/0           :: () -> #{cbcl_rs_git_revision := binary(),
%%                                   cbcl_core_version    := binary(),
%%                                   cbcl_erl_version     := binary()}
%%
%% All bodies below are stubs — when the NIF loads via on_load they are
%% replaced atomically by the rustler-emitted natives. If load_nif fails
%% the stubs raise nif_not_loaded so the failure is loud rather than
%% silent (cf. erlang:nif_error/1 docs).

-module(cbcl_erl).

-export([parse_message/1,
         parse_message_lax/1,
         verify_dialect/1,
         versions/0]).

-on_load(init/0).

init() ->
    PrivDir = case code:priv_dir(cbcl_router) of
        {error, bad_name} -> "priv";
        Dir               -> Dir
    end,
    erlang:load_nif(filename:join(PrivDir, "libcbcl_erl"), 0).

parse_message(_Bytes)     -> erlang:nif_error(nif_not_loaded).
parse_message_lax(_Bytes) -> erlang:nif_error(nif_not_loaded).
verify_dialect(_Bytes)    -> erlang:nif_error(nif_not_loaded).
versions()                -> erlang:nif_error(nif_not_loaded).
