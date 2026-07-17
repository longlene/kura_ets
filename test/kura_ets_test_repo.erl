-module(kura_ets_test_repo).
-moduledoc false.

-behaviour(kura_repo).

-export([otp_app/0]).

otp_app() -> kura_ets.
