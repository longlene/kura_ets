-module(kura_ets_test_user).
-moduledoc false.

-include_lib("kura/include/kura.hrl").

-export([table/0, fields/0]).

table() -> ~"ets_users".

fields() ->
    [
        #kura_field{name = id, type = id, primary_key = true, nullable = false},
        #kura_field{name = name, type = string},
        #kura_field{name = age, type = integer},
        #kura_field{name = active, type = boolean, default = true}
    ].
