/*
 * cbcl_ristretto.c — minimal Ristretto255 NIF wrapper
 *
 * Bridges libsodium's Ristretto255 group operations (which enacl 1.x does
 * not expose) into Erlang.  Exposes exactly what cbcl-crypto-spake2 needs:
 *
 *   from_hash/1                64-byte uniform input → 32-byte point
 *   scalar_reduce/1            64-byte input         → 32-byte scalar
 *   scalarmult/2               (32-byte scalar, 32-byte point) → 32-byte point
 *   scalarmult_base/1          32-byte scalar → 32-byte point
 *   add/2                      (32-byte point, 32-byte point) → 32-byte point
 *   sub/2                      (32-byte point, 32-byte point) → 32-byte point
 */

#include <erl_nif.h>
#include <sodium.h>
#include <string.h>

#define POINT_SIZE crypto_core_ristretto255_BYTES   /* 32 */
#define SCALAR_SIZE crypto_core_ristretto255_SCALARBYTES /* 32 */
#define UNIFORM_SIZE crypto_core_ristretto255_HASHBYTES  /* 64 */

static ERL_NIF_TERM mk_atom(ErlNifEnv *env, const char *s) {
    ERL_NIF_TERM a;
    if (enif_make_existing_atom(env, s, &a, ERL_NIF_LATIN1)) return a;
    return enif_make_atom(env, s);
}

static ERL_NIF_TERM mk_error(ErlNifEnv *env, const char *reason) {
    return enif_make_tuple2(env, mk_atom(env, "error"), mk_atom(env, reason));
}

static int load_libsodium(ErlNifEnv *env, void **priv, ERL_NIF_TERM info) {
    (void)env; (void)priv; (void)info;
    return sodium_init() < 0 ? -1 : 0;
}

static ERL_NIF_TERM ristretto_from_hash(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary in;
    if (argc != 1 || !enif_inspect_binary(env, argv[0], &in) || in.size != UNIFORM_SIZE)
        return enif_make_badarg(env);
    ErlNifBinary out;
    if (!enif_alloc_binary(POINT_SIZE, &out)) return mk_error(env, "alloc_failed");
    if (crypto_core_ristretto255_from_hash(out.data, in.data) != 0) {
        enif_release_binary(&out);
        return mk_error(env, "from_hash_failed");
    }
    return enif_make_binary(env, &out);
}

static ERL_NIF_TERM ristretto_scalar_reduce(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary in;
    if (argc != 1 || !enif_inspect_binary(env, argv[0], &in) || in.size != UNIFORM_SIZE)
        return enif_make_badarg(env);
    ErlNifBinary out;
    if (!enif_alloc_binary(SCALAR_SIZE, &out)) return mk_error(env, "alloc_failed");
    crypto_core_ristretto255_scalar_reduce(out.data, in.data);
    return enif_make_binary(env, &out);
}

static ERL_NIF_TERM ristretto_scalarmult(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary n, p;
    if (argc != 2
        || !enif_inspect_binary(env, argv[0], &n) || n.size != SCALAR_SIZE
        || !enif_inspect_binary(env, argv[1], &p) || p.size != POINT_SIZE)
        return enif_make_badarg(env);
    ErlNifBinary out;
    if (!enif_alloc_binary(POINT_SIZE, &out)) return mk_error(env, "alloc_failed");
    if (crypto_scalarmult_ristretto255(out.data, n.data, p.data) != 0) {
        enif_release_binary(&out);
        return mk_error(env, "scalarmult_failed");
    }
    return enif_make_binary(env, &out);
}

static ERL_NIF_TERM ristretto_scalarmult_base(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary n;
    if (argc != 1 || !enif_inspect_binary(env, argv[0], &n) || n.size != SCALAR_SIZE)
        return enif_make_badarg(env);
    ErlNifBinary out;
    if (!enif_alloc_binary(POINT_SIZE, &out)) return mk_error(env, "alloc_failed");
    if (crypto_scalarmult_ristretto255_base(out.data, n.data) != 0) {
        enif_release_binary(&out);
        return mk_error(env, "scalarmult_base_failed");
    }
    return enif_make_binary(env, &out);
}

static ERL_NIF_TERM ristretto_add(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary p, q;
    if (argc != 2
        || !enif_inspect_binary(env, argv[0], &p) || p.size != POINT_SIZE
        || !enif_inspect_binary(env, argv[1], &q) || q.size != POINT_SIZE)
        return enif_make_badarg(env);
    ErlNifBinary out;
    if (!enif_alloc_binary(POINT_SIZE, &out)) return mk_error(env, "alloc_failed");
    if (crypto_core_ristretto255_add(out.data, p.data, q.data) != 0) {
        enif_release_binary(&out);
        return mk_error(env, "add_failed");
    }
    return enif_make_binary(env, &out);
}

static ERL_NIF_TERM ristretto_sub(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary p, q;
    if (argc != 2
        || !enif_inspect_binary(env, argv[0], &p) || p.size != POINT_SIZE
        || !enif_inspect_binary(env, argv[1], &q) || q.size != POINT_SIZE)
        return enif_make_badarg(env);
    ErlNifBinary out;
    if (!enif_alloc_binary(POINT_SIZE, &out)) return mk_error(env, "alloc_failed");
    if (crypto_core_ristretto255_sub(out.data, p.data, q.data) != 0) {
        enif_release_binary(&out);
        return mk_error(env, "sub_failed");
    }
    return enif_make_binary(env, &out);
}

static ErlNifFunc nif_funcs[] = {
    {"from_hash",       1, ristretto_from_hash,       0},
    {"scalar_reduce",   1, ristretto_scalar_reduce,   0},
    {"scalarmult",      2, ristretto_scalarmult,      0},
    {"scalarmult_base", 1, ristretto_scalarmult_base, 0},
    {"add",             2, ristretto_add,             0},
    {"sub",             2, ristretto_sub,             0}
};

ERL_NIF_INIT(cbcl_ristretto, nif_funcs, load_libsodium, NULL, NULL, NULL)
