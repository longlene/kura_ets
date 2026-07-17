-module(kura_ets_smoke_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("kura/include/kura.hrl").

-define(REPO, kura_ets_test_repo).
-define(SCHEMA, kura_ets_test_user).

smoke_test_() ->
    {setup, fun setup/0, fun teardown/1, fun(_) ->
        [
            {"insert applies defaults and returns the row", fun insert_returns_row/0},
            {"duplicate primary key is a changeset error", fun duplicate_pk/0},
            {"get / get_by / one fetch by key", fun get_roundtrip/0},
            {"all with where, order_by, limit, offset", fun query_pipeline/0},
            {"like / in / between / is_nil conditions", fun where_conditions/0},
            {"update changes a row in place", fun update_row/0},
            {"delete removes the row", fun delete_row/0},
            {"update_all and delete_all return counts", fun bulk_ops/0},
            {"insert_all with returning", fun bulk_insert/0},
            {"aggregates: count, sum, avg, min, max", fun aggregates/0},
            {"on_conflict upsert semantics", fun upsert/0},
            {"unsupported queries fail loudly", fun unsupported/0},
            {"raw SQL is rejected", fun raw_sql/0}
        ]
    end}.

setup() ->
    %% Resolved keys are set explicitly (not via `backend`): kura only
    %% resolves backend aggregators at application start, and another
    %% fixture may already have started it.
    application:set_env(kura, repos, #{
        ?REPO => #{
            backend => kura_backend_ets,
            dialect => kura_ets_dialect,
            pool_module => kura_ets_pool,
            driver_module => kura_ets_driver
        }
    }),
    {ok, _} = application:ensure_all_started(kura),
    %% kura's app start only launches pools for env set before boot;
    %% start it explicitly so repeated fixtures are independent of
    %% application start order.
    case kura_ets_pool:start_pool(?REPO, #{}) of
        {ok, _} -> ok;
        {error, {already_started, _}} -> ok
    end,
    ok.

teardown(_) ->
    kura_ets_pool:stop_pool(?REPO),
    application:unset_env(kura, repos).

reset() ->
    ok = kura_ets_pool:reset(?REPO).

insert(Params) ->
    CS = kura_changeset:cast(?SCHEMA, #{}, Params, [id, name, age, active]),
    kura_repo_worker:insert(?REPO, CS).

seed() ->
    reset(),
    {ok, _} = insert(#{id => 1, name => ~"alice", age => 30}),
    {ok, _} = insert(#{id => 2, name => ~"bob", age => 25}),
    {ok, _} = insert(#{id => 3, name => ~"carol", age => 35, active => false}),
    ok.

insert_returns_row() ->
    reset(),
    {ok, Row} = insert(#{id => 1, name => ~"alice", age => 30}),
    ?assertEqual(1, maps:get(id, Row)),
    ?assertEqual(~"alice", maps:get(name, Row)),
    %% `active` was not set: the schema default applies.
    ?assertEqual(true, maps:get(active, Row)).

duplicate_pk() ->
    reset(),
    {ok, _} = insert(#{id => 1, name => ~"alice"}),
    {error, CS} = insert(#{id => 1, name => ~"impostor"}),
    ?assertMatch(#kura_changeset{valid = false}, CS).

get_roundtrip() ->
    seed(),
    {ok, Row} = kura_repo_worker:get(?REPO, ?SCHEMA, 2),
    ?assertEqual(~"bob", maps:get(name, Row)),
    {ok, Row2} = kura_repo_worker:get_by(?REPO, ?SCHEMA, [{name, ~"carol"}]),
    ?assertEqual(3, maps:get(id, Row2)),
    ?assertEqual({error, not_found}, kura_repo_worker:get(?REPO, ?SCHEMA, 99)),
    Q = kura_query:where(kura_query:from(?SCHEMA), {age, '>', 32}),
    {ok, One} = kura_repo_worker:one(?REPO, Q),
    ?assertEqual(~"carol", maps:get(name, One)).

query_pipeline() ->
    seed(),
    Q0 = kura_query:from(?SCHEMA),
    Q1 = kura_query:where(Q0, {active, true}),
    Q2 = kura_query:order_by(Q1, [{age, desc}]),
    {ok, Rows} = kura_repo_worker:all(?REPO, Q2),
    ?assertEqual([~"alice", ~"bob"], [maps:get(name, R) || R <- Rows]),
    Q3 = kura_query:limit(kura_query:order_by(Q0, [{id, asc}]), 2),
    {ok, Rows2} = kura_repo_worker:all(?REPO, Q3),
    ?assertEqual([1, 2], [maps:get(id, R) || R <- Rows2]),
    Q4 = kura_query:offset(kura_query:order_by(Q0, [{id, asc}]), 1),
    {ok, Rows3} = kura_repo_worker:all(?REPO, Q4),
    ?assertEqual([2, 3], [maps:get(id, R) || R <- Rows3]),
    Q5 = kura_query:select(kura_query:order_by(Q0, [{id, asc}]), [id, name]),
    {ok, [First | _]} = kura_repo_worker:all(?REPO, Q5),
    ?assertEqual(#{id => 1, name => ~"alice"}, First).

where_conditions() ->
    seed(),
    {ok, _} = insert(#{id => 4, name => ~"dave"}),
    Q = kura_query:from(?SCHEMA),
    {ok, LikeRows} = kura_repo_worker:all(?REPO, kura_query:where(Q, {name, like, ~"%a%"})),
    ?assertEqual(
        [~"alice", ~"carol", ~"dave"],
        lists:sort([maps:get(name, R) || R <- LikeRows])
    ),
    {ok, InRows} = kura_repo_worker:all(?REPO, kura_query:where(Q, {id, in, [1, 3]})),
    ?assertEqual([1, 3], lists:sort([maps:get(id, R) || R <- InRows])),
    {ok, BetweenRows} = kura_repo_worker:all(
        ?REPO, kura_query:where(Q, {age, between, {26, 34}})
    ),
    ?assertEqual([~"alice"], [maps:get(name, R) || R <- BetweenRows]),
    %% dave has no age: NULL matches is_nil and no comparison.
    {ok, NilRows} = kura_repo_worker:all(?REPO, kura_query:where(Q, {age, is_nil})),
    ?assertEqual([~"dave"], [maps:get(name, R) || R <- NilRows]),
    {ok, CmpRows} = kura_repo_worker:all(?REPO, kura_query:where(Q, {age, '<', 100})),
    ?assertNot(lists:member(~"dave", [maps:get(name, R) || R <- CmpRows])).

update_row() ->
    seed(),
    {ok, Row} = kura_repo_worker:get(?REPO, ?SCHEMA, 1),
    CS = kura_changeset:cast(?SCHEMA, Row, #{age => 31}, [age]),
    {ok, Updated} = kura_repo_worker:update(?REPO, CS),
    ?assertEqual(31, maps:get(age, Updated)),
    {ok, Reloaded} = kura_repo_worker:get(?REPO, ?SCHEMA, 1),
    ?assertEqual(31, maps:get(age, Reloaded)).

delete_row() ->
    seed(),
    {ok, Row} = kura_repo_worker:get(?REPO, ?SCHEMA, 2),
    CS = kura_changeset:cast(?SCHEMA, Row, #{}, []),
    {ok, _} = kura_repo_worker:delete(?REPO, CS),
    ?assertEqual({error, not_found}, kura_repo_worker:get(?REPO, ?SCHEMA, 2)).

bulk_ops() ->
    seed(),
    Q = kura_query:where(kura_query:from(?SCHEMA), {active, true}),
    {ok, N} = kura_repo_worker:update_all(?REPO, Q, #{age => 0}),
    ?assertEqual(2, N),
    {ok, Zeroed} = kura_repo_worker:all(
        ?REPO, kura_query:where(kura_query:from(?SCHEMA), {age, 0})
    ),
    ?assertEqual(2, length(Zeroed)),
    {ok, D} = kura_repo_worker:delete_all(
        ?REPO, kura_query:where(kura_query:from(?SCHEMA), {age, 0})
    ),
    ?assertEqual(2, D),
    {ok, Left} = kura_repo_worker:all(?REPO, kura_query:from(?SCHEMA)),
    ?assertEqual([3], [maps:get(id, R) || R <- Left]).

bulk_insert() ->
    reset(),
    Entries = [
        #{id => 10, name => ~"x", age => 1},
        #{id => 11, name => ~"y", age => 2}
    ],
    {ok, 2} = kura_repo_worker:insert_all(?REPO, ?SCHEMA, Entries),
    {ok, 2, Rows} = kura_repo_worker:insert_all(
        ?REPO,
        ?SCHEMA,
        [#{id => 12, name => ~"z", age => 3}, #{id => 13, name => ~"w", age => 4}],
        #{returning => true}
    ),
    ?assertEqual([12, 13], lists:sort([maps:get(id, R) || R <- Rows])),
    {ok, Count} = kura_repo_worker:count(?REPO, kura_query:from(?SCHEMA)),
    ?assertEqual(4, Count).

aggregates() ->
    seed(),
    Q = kura_query:from(?SCHEMA),
    ?assertEqual({ok, 3}, kura_repo_worker:count(?REPO, Q)),
    ?assertEqual({ok, 90}, kura_repo_worker:aggregate(?REPO, Q, {sum, age})),
    ?assertEqual({ok, 30.0}, kura_repo_worker:aggregate(?REPO, Q, {avg, age})),
    ?assertEqual({ok, 25}, kura_repo_worker:aggregate(?REPO, Q, {min, age})),
    ?assertEqual({ok, 35}, kura_repo_worker:aggregate(?REPO, Q, {max, age})),
    %% Empty set: sum is NULL, the 4-arity default applies.
    Empty = kura_query:where(Q, {id, '>', 1000}),
    ?assertEqual({ok, 0}, kura_repo_worker:aggregate(?REPO, Empty, {sum, age}, 0)).

upsert() ->
    reset(),
    {ok, _} = insert(#{id => 1, name => ~"alice", age => 30}),
    CS = kura_changeset:cast(?SCHEMA, #{}, #{id => 1, name => ~"alice2"}, [id, name]),
    %% DO NOTHING: existing row kept, no row returned.
    {ok, Kept} = kura_repo_worker:insert(?REPO, CS, #{on_conflict => {id, nothing}}),
    ?assertEqual(~"alice2", maps:get(name, Kept)),
    {ok, Stored} = kura_repo_worker:get(?REPO, ?SCHEMA, 1),
    ?assertEqual(~"alice", maps:get(name, Stored)),
    %% replace: field overwritten, other fields kept.
    CS2 = kura_changeset:cast(?SCHEMA, #{}, #{id => 1, name => ~"alice3"}, [id, name]),
    {ok, Replaced} = kura_repo_worker:insert(
        ?REPO, CS2, #{on_conflict => {id, {replace, [name]}}}
    ),
    ?assertEqual(~"alice3", maps:get(name, Replaced)),
    ?assertEqual(30, maps:get(age, Replaced)).

unsupported() ->
    seed(),
    Q = kura_query:join(kura_query:from(?SCHEMA), inner, other, {id, user_id}),
    ?assertMatch({error, {kura_ets_unsupported, joins}}, kura_repo_worker:all(?REPO, Q)),
    Q2 = kura_query:group_by(kura_query:from(?SCHEMA), [age]),
    ?assertMatch({error, {kura_ets_unsupported, group_by}}, kura_repo_worker:all(?REPO, Q2)).

raw_sql() ->
    ?assertMatch(
        {error, {kura_ets, raw_sql_unsupported}},
        kura_repo_worker:query(?REPO, ~"SELECT 1", [])
    ).
