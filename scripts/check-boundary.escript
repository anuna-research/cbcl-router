#!/usr/bin/env escript
%% -*- erlang -*-
%%! -noinput

%% check-boundary.escript
%%
%% Verifies the purity-boundary rule from SPEC-007 Section 7 Enforcement:
%%   crypto_core.* modules MUST NOT call auth_shell.* or any of the
%%   forbidden OTP I/O / networking modules listed in FORBIDDEN_OTP.
%%
%% Usage:
%%   escript scripts/check-boundary.escript [ebin_dir ...]
%%
%% If no ebin_dir is given, all _build/*/lib/cbcl_router/ebin paths found
%% under the working directory are checked.
%%
%% Exit codes:
%%   0  all crypto_core modules respect the purity boundary
%%   1  one or more boundary violations found
%%   2  usage / infrastructure error (missing ebin, xref failure)

-define(CRYPTO_PREFIX,     "cbcl-crypto-").
-define(AUTH_SHELL_PREFIX, "cbcl-auth-shell-").

%% Forbidden OTP applications / modules: inet/file/mnesia/networking.
-define(FORBIDDEN_OTP, [
    %% file I/O
    file,
    %% networking
    inet, gen_tcp, gen_udp, gen_sctp, ssl, socket,
    %% higher-level networking
    inets, httpc, ftp, tftp,
    %% distributed storage
    mnesia,
    %% HTTP client (OTP 27+)
    http_client
]).

main(Args) ->
    EbinDirs = case Args of
        [] ->
            case filelib:wildcard("_build/*/lib/cbcl_router/ebin") of
                [] ->
                    io:format("ERROR: no compiled ebin found under _build/.~n"
                              "       Run `rebar3 compile` first.~n"),
                    halt(2);
                Ds -> Ds
            end;
        _ ->
            Args
    end,

    io:format("==> boundary-check: scanning ~w ebin dir(s)~n", [length(EbinDirs)]),

    case xref:start(boundary_check) of
        {ok, _Pid}                      -> ok;
        {error, {already_started, _}}   -> ok
    end,
    xref:set_default(boundary_check, [{verbose, false}, {warnings, false}]),

    lists:foreach(fun(Dir) ->
        case xref:add_directory(boundary_check, Dir) of
            {ok, Mods} ->
                io:format("    loaded ~w module(s) from ~s~n", [length(Mods), Dir]);
            {error, _, {module_clash, _}} ->
                %% Skip duplicate ebin dirs (e.g. _build/default and _build/test
                %% both contain the same modules when running rebar3 eunit).
                ok;
            {error, _, Reason} ->
                io:format("ERROR: cannot add ~s: ~p~n", [Dir, Reason]),
                xref:stop(boundary_check),
                halt(2)
        end
    end, EbinDirs),

    {ok, AllCalls} = xref:q(boundary_check, "E"),
    xref:stop(boundary_check),

    Violations = [
        {Caller, Callee}
        || {Caller = {CallerMod, _, _}, Callee = {CalleeMod, _, _}} <- AllCalls,
           is_crypto_core(CallerMod),
           is_forbidden(CalleeMod)
    ],

    Unique = lists:usort(Violations),

    case Unique of
        [] ->
            io:format("==> boundary-check PASSED~n"),
            halt(0);
        _ ->
            io:format("~n==> boundary-check FAILED: ~w violation(s)~n~n",
                      [length(Unique)]),
            lists:foreach(fun({Caller, Callee}) ->
                {CM, CF, CA} = Caller,
                {DM, DF, DA} = Callee,
                io:format("  ~p:~p/~w  -->  ~p:~p/~w~n",
                          [CM, CF, CA, DM, DF, DA])
            end, Unique),
            io:format("~ncrypto_core.* MUST NOT import from auth_shell.*"
                      " or inet/file/mnesia/OTP networking (SPEC-007 §7)~n"),
            halt(1)
    end.

is_crypto_core(Mod) ->
    lists:prefix(?CRYPTO_PREFIX, atom_to_list(Mod)).

is_forbidden(Mod) ->
    ModStr = atom_to_list(Mod),
    lists:prefix(?AUTH_SHELL_PREFIX, ModStr)
    orelse lists:member(Mod, ?FORBIDDEN_OTP).
