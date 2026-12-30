from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile

from .verification_gate import positive, require
from .verification_runner import invoke


REVIEWS_BRANCH = "device-reviews"
MAX_REVIEW_AGE = timedelta(days=7)
MAX_CLOCK_SKEW = timedelta(minutes=5)
HEX_SHA256 = re.compile(r"^[0-9a-f]{64}$")
SMOKE_ARGS = {
    "quick": ("--tier", "quick", "--expect-mode", "prod", "--release-check"),
    "core": ("--tier", "core", "--expect-mode", "dev"),
    "matrix": ("--tier", "matrix", "--expect-mode", "prod", "--scenes", "color,hud,leaderboard",
               "--viewports", "4x3,1280x720"),
    "pointer": ("--tier", "pointer", "--expect-mode", "dev"),
}
LUA_VERIFY = """
local json = require("dkjson")
local verifier = require("tools.device_receipt")
local function slurp(path)
  local handle = assert(io.open(path, "rb"))
  local data = assert(handle:read("*a"))
  handle:close()
  return data
end
local request = assert(json.decode(io.read("a")))
local ok, reason = verifier.verify(
  request.candidate_root, request.smoke_args, request.environment,
  slurp(request.receipt_path), slurp(request.report_path), request.authority
)
if not ok then
  io.stderr:write(tostring(reason), "\\n")
  os.exit(1)
end
"""


def is_link_or_junction(path):
    check_junction = getattr(os.path, "isjunction", lambda _: False)
    return os.path.islink(path) or check_junction(path)


def check_entry_mode(path):
    require(not is_link_or_junction(path), f"候选检出包含符号链接或重解析点：{path}")
    mode = os.lstat(path).st_mode
    require(stat.S_ISREG(mode) or stat.S_ISDIR(mode), f"候选检出包含特殊文件：{path}")


def sanitize_candidate(candidate_root):
    root = Path(candidate_root)
    require(root.exists(), f"候选检出不存在：{root}")
    check_entry_mode(root)
    require(root.is_dir(), f"候选检出不是目录：{root}")
    for current, folders, files in os.walk(root, followlinks=False):
        base = Path(current)
        for folder in list(folders):
            check_entry_mode(base / folder)
        if ".git" in folders:
            folders.remove(".git")
            staged = invoke(["git", "-C", str(root), "ls-files", "-s", "-z"], 30)
            for entry in filter(None, staged.split("\0")):
                require(not entry.startswith(("120000 ", "160000 ")), f"候选索引含链接或子模块：{entry}")
        for name in files:
            check_entry_mode(base / name)


def github_reader(repository):
    def read(route):
        media = "application/vnd.github.raw+json" if route.startswith("contents/") else "application/vnd.github+json"
        completed = subprocess.run(
            ["gh", "api", "-H", f"Accept: {media}", f"repos/{repository}/{route}"],
            capture_output=True, timeout=60,
        )
        if completed.returncode != 0:
            detail = completed.stderr.decode("utf-8", "replace").strip()
            raise ValueError(f"无法读取可信实机凭证 {route}：{detail}")
        return completed.stdout

    return read


def read_bytes(reader, route):
    try:
        raw = reader(route)
    except (KeyError, OSError, ValueError) as error:
        raise ValueError(f"缺少可信实机凭证 {route}") from error
    require(isinstance(raw, (bytes, bytearray)) and len(raw) > 0, f"可信实机凭证为空：{route}")
    return bytes(raw)


def read_object(reader, route):
    raw = read_bytes(reader, route)
    try:
        parsed = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as error:
        raise ValueError(f"可信实机凭证损坏：{route}") from error
    require(isinstance(parsed, dict), f"可信实机凭证必须是对象：{route}")
    return parsed


def review_snapshot(reader):
    branch = read_object(reader, f"branches/{REVIEWS_BRANCH}")
    require(branch.get("name") == REVIEWS_BRANCH and branch.get("protected") is True,
            "实机复核分支未受保护")
    revision = branch["commit"]["sha"]
    require(re.fullmatch("[0-9a-f]{40}", revision), "实机复核分支缺少提交标识")
    return revision


def check_fresh_timestamp(raw_timestamp):
    require(isinstance(raw_timestamp, str) and bool(raw_timestamp.strip()), "复核记录缺少时间")
    try:
        created = datetime.fromisoformat(raw_timestamp.replace("Z", "+00:00"))
    except ValueError as error:
        raise ValueError("复核记录时间格式非法") from error
    require(created.tzinfo is not None, "复核记录时间缺少时区")
    age = datetime.now(timezone.utc) - created.astimezone(timezone.utc)
    require(-MAX_CLOCK_SKEW <= age <= MAX_REVIEW_AGE, "复核记录已过期或时间异常")


def check_comment(comment, repository, issue_number, comment_id, submitter_id, allowed_reviewers, tier):
    expected_issue = f"https://api.github.com/repos/{repository}/issues/{issue_number}"
    require(comment.get("id") == comment_id and str(comment.get("issue_url", "")).rstrip("/") == expected_issue,
            "复核评论标识或归属议题不匹配")
    user = comment.get("user")
    require(isinstance(user, dict) and user.get("type") == "User" and positive(user.get("id")),
            "复核人必须是真实平台用户")
    actor_id = user["id"]
    require(actor_id != submitter_id, "禁止提交者自审实机回执")
    allowed = allowed_reviewers.get(str(actor_id)) if isinstance(allowed_reviewers, dict) else None
    require(isinstance(allowed, list) and tier in allowed, f"复核人无 {tier} 档位授权")
    check_fresh_timestamp(comment.get("created_at"))
    require(comment.get("updated_at") == comment["created_at"], "复核评论已编辑，须重新签核")
    return actor_id


def check_review_payload(body, repository, pr_number, tier, expected_sha):
    require(isinstance(body, str) and bool(body.strip()), "复核评论正文为空")
    try:
        review = json.loads(body)
    except ValueError as error:
        raise ValueError("复核评论正文不是合法 JSON") from error
    require(isinstance(review, dict), "复核载荷必须是 JSON 对象")
    require(review.get("repository") == repository and type(review.get("pr")) is int and review["pr"] == pr_number
            and review.get("tier") == tier and review.get("decision") == "approve"
            and review.get("receipt_sha256") == expected_sha, "复核载荷与目标 PR、档位或回执摘要不符")
    sessions = review.get("sessions")
    require(isinstance(sessions, list) and bool(sessions)
            and all(isinstance(item, str) and bool(item.strip()) for item in sessions), "复核会话列表为空或非法")
    return sessions


def run_lua_verifier(verifier_root, candidate_root, tier, environment, receipt_bytes, report_bytes, authority):
    trusted = Path(verifier_root).resolve()
    require((trusted / "tools/device_receipt.lua").is_file(), "受保护检出缺少 tools/device_receipt.lua")
    with tempfile.TemporaryDirectory(prefix="se-device-verify-") as stage:
        folder = Path(stage)
        receipt_path = folder / "receipt.json"
        report_path = folder / "report.json"
        receipt_path.write_bytes(receipt_bytes)
        report_path.write_bytes(report_bytes)
        payload = json.dumps({
            "candidate_root": Path(candidate_root).resolve().as_posix(),
            "smoke_args": list(SMOKE_ARGS[tier]),
            "environment": environment,
            "receipt_path": receipt_path.as_posix(),
            "report_path": report_path.as_posix(),
            "authority": authority,
        })
        completed = subprocess.run(
            ["lua", "-e", LUA_VERIFY],
            input=payload, cwd=trusted, capture_output=True, encoding="utf-8", timeout=60,
        )
        require(completed.returncode == 0, f"实机回执核验阻断（{tier}）：{completed.stderr.strip()}")


def verify_devices(candidate_root, tiers, repository, pr, reader=None, verifier_root=Path(".")):
    ordered = list(tiers)
    if not ordered:
        return []
    sanitize_candidate(candidate_root)
    require(isinstance(repository, str) and "/" in repository, "仓库标识非法")
    require(isinstance(pr, dict) and positive(pr.get("number"))
            and isinstance(pr.get("user"), dict) and positive(pr["user"].get("id")), "缺少有效 PR 提交者身份")
    pr_number = pr["number"]
    submitter_id = pr["user"]["id"]
    fetch = github_reader(repository) if reader is None else reader
    revision = review_snapshot(fetch)
    policy = read_object(fetch, f"contents/policy.json?ref={revision}")
    issue_number = policy.get("issue")
    require(positive(issue_number), "实机策略缺少有效复核议题号")
    issue = read_object(fetch, f"issues/{issue_number}")
    require(issue.get("state") == "open" and "pull_request" not in issue, "实机复核议题未开启或类型错误")
    environment = policy.get("environment")
    require(isinstance(environment, dict), "实机策略缺少环境基线")
    active_all = policy.get("active")
    active_pr = active_all.get(str(pr_number)) if isinstance(active_all, dict) else None
    require(isinstance(active_pr, dict), f"PR #{pr_number} 尚无有效实机授权记录")
    verified = []
    for tier in ordered:
        require(tier in SMOKE_ARGS, f"未知实机档位：{tier}")
        slot = active_pr.get(tier)
        require(isinstance(slot, dict) and positive(slot.get("comment"))
                and isinstance(slot.get("receipt_sha256"), str)
                and bool(HEX_SHA256.match(slot["receipt_sha256"])), f"缺少有效 {tier} 档位激活授权")
        comment_id = slot["comment"]
        expected_sha = slot["receipt_sha256"]
        comment = read_object(fetch, f"issues/comments/{comment_id}")
        actor_id = check_comment(comment, repository, issue_number, comment_id, submitter_id,
                                 policy.get("reviewers"), tier)
        sessions = check_review_payload(comment.get("body"), repository, pr_number, tier, expected_sha)
        receipt_bytes = read_bytes(fetch, f"contents/{pr_number}/{tier}/receipt.json?ref={revision}")
        report_bytes = read_bytes(fetch, f"contents/{pr_number}/{tier}/report.json?ref={revision}")
        require(hashlib.sha256(receipt_bytes).hexdigest() == expected_sha, f"{tier} 回执字节与激活摘要不匹配")
        authority = {
            "kind": "review",
            "id": f"github-comment:{comment_id}",
            "actor": str(actor_id),
            "submitter": str(submitter_id),
            "receipt_sha256": expected_sha,
            "sessions": sessions,
        }
        run_lua_verifier(verifier_root, candidate_root, tier, environment, receipt_bytes, report_bytes, authority)
        verified.append({"tier": tier, "comment": comment_id, "receipt_sha256": expected_sha})
    require(review_snapshot(fetch) == revision, "复核分支已变化，请重新核验授权")
    return verified
