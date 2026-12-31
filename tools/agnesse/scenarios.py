from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class FixedFailure:
    seed_file: str
    assertion: str
    field: str
    actual: object


@dataclass(frozen=True)
class Scenario:
    id: str
    page: str
    label: str
    row: tuple[str, ...]
    actual: str
    target: Path
    guard: str
    replacement: str
    fixed: tuple[FixedFailure, ...] = ()


PURCHASE = Path("server/gate/purchase.lua")
PERSISTENCE = Path("server/gate/persistence.lua")
SCENARIOS = (
    Scenario(
        "PURCHASE-PAID-QUEUE-C-CONFLICT", "ReviveShop.PurchasePaidQueue", "paid-queue",
        ("check", "receipt at;", "2", "C:false:conflict"), "B:false:purchase_timeout", PURCHASE,
        "o.phase == PHASE.AWAITING_CHARGE and now >= o.deadline_s",
        "(o.phase == PHASE.AWAITING_CHARGE or o.phase == PHASE.PERSISTING) and now >= o.deadline_s",
    ),
    Scenario(
        "ACCOUNT-RETRY-ONCE", "ReviveShop.AccountRetry", "account-retry",
        ("check", "read;", "SIZE", "1"), "2", PURCHASE,
        "if ex ~= nil then\n      local same = type(ex)",
        "if ex == false then\n      local same = type(ex)",
        (FixedFailure("account-unknown", "account-once", "SIZE", 2),),
    ),
    Scenario(
        "LEADERBOARD-SOURCE-ONCE", "ReviveShop.LeaderboardRetry", "leaderboard-source",
        ("check", "read;", "lifetime", "7"), "8", PERSISTENCE,
        "local nv = assert(math.tointeger(math.min(MAX_SCORE, rec[field] + delta)))",
        "local nv = assert(math.tointeger(math.min(MAX_SCORE, rec[field] + delta + 1)))",
        (FixedFailure("leaderboard-retry", "source-once", "lifetime", 8),),
    ),
    Scenario(
        "PAID-REVIVE-SINGLE-PANEL", "ReviveShop.PaidRevive", "paid-revive-slot",
        ("check", "read;", "panels", "1"), "2", PURCHASE,
        "then return PAID_REVIVE_SLOT end", "then return product end",
        (FixedFailure("paid-revive-exclusive", "one-panel", "panels", 2),),
    ),
    Scenario(
        "STALE-REVIVE-KEEP-REJECTED", "ReviveShop.StaleRevive", "stale-revive",
        ("check", "read;", "revive_result", "OLD-K:keep_revive:false:invalid_state"),
        "OLD-K:keep_revive:true", PURCHASE,
        "(not quote.ok or quote.entity_id ~= order.quote.entity_id)", "(not quote.ok)",
        (
            FixedFailure("paid-revive-old-generation", "generation-rejected", "revive_result", "OLD:keep_revive:true"),
            FixedFailure("paid-revive-old-session", "session-rejected", "revive_result", "OLD:keep_revive:true"),
        ),
    ),
)
