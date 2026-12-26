# Gate change audit

rv records changes to the gate itself in the hash-chained `audit.jsonl`:

- `policy.changed`: a machine or repo `policy.toml` save, rollback or
  reinitialize. It carries the revision, content hash, rule count and the
  prior revision, and `ends_at` when all it does is add rules that end. The
  repo workspace is shown with the home directory as `~`. A save that puts
  the last revision back over a file edited by hand is a change too: it keeps
  that revision's number, and `prior_hash` and `prior_rule_count` are the
  edited file's.
- `config.changed`: the safety level, `guard.hosts.<host>`, `guard.mode`,
  packs, the allowlist, `secrets.json` definitions, a new value for a key rv
  already holds (`secrets.value`, by name), `rv egress approve|deny`,
  `analytics.enabled` (`rv analytics on|off`), a project's live key
  (`keys.live`, by key name and project, from `rv keys <service> live|test`), and the
  policy ceiling (`policy.ceiling`, from `rv policy
  ceiling set`). It carries the prior and new values; for the ceiling these
  are content hashes, plus its rule count and `egress_hosts` bound.
- `policy.managed`: an accepted organization serial, or a bundle that stops
  verifying, is removed, or changes.

Every event carries `authorized_by` (the owner check that passed, the
organization signature, why nobody was asked, or `none`) and `direction`. Events name rule ids,
secret names and hosts only. They never include command text, secret values
or policy bodies.

## Who approved it

Every write takes a `ChangeAuthority`, and `ConfigChangeAudit.commit` weighs
it against the direction the store worked out, for most stores under the
file's lock (the spend limit and a temporary block work it out before you are
asked). A change
that is not known to tighten the gate is refused unless one of these holds,
and then neither the log nor the file is touched:

- The owner said yes. The approval is a value only an owner check can make
  (it cannot be copied, and preflight's `owner-check-spi` names the files that
  may make one), so a command that forgets to ask does not compile or is
  refused at the write. The CLI exits 77 with "the … change needs the owner,
  who was not asked, so it was not made".
- The organization's policy bundle made it (the log says so when the bundle is
  not signed).
- It is on the short list of loosenings rv makes without asking
  (`ChangeAuthority.Unasked`): an agent's rule that ends on its own, `rv auto
  on` taken back because the judge never answered, a box's git access from the
  GitHub sign-in rv holds, and rv's own key commands. Each is good only for its
  own kind of change, and the log says which: `owner not asked (…)`. The key
  commands ask nothing and also run without a terminal; what keeps an agent
  from running them is the guard (KEYS-02).

## Write-ahead and direction

The event is appended before the change is written. Waits on the log's locks
are bounded (one second by default). When the log cannot take the event,
because it is unwritable or its lock is not free in time, enforcement comes
before audit completeness:

- A change known to tighten the gate is made anyway. rv warns on stderr and
  tries once more to record it afterwards, with the reason `recorded after
  the change; the audit log was unavailable` and the change's own time in
  `changed_at`. The warning names the event kind, subject and that time.
  (Events have no id.)
- Any other change is refused, and nothing is written. This covers a change
  that loosens the gate, a mixed change, and one that cannot be classified.
  The CLI exits 74 (`EX_IOERR`) with "the audit log could not record the …
  change, so it was not made".

How each change is classified:

| Change | Tightening when |
| --- | --- |
| Policy revision | every new or changed rule is a deny and `PolicyDiffRisk` finds nothing in the replacement. Any removed or relaxed deny or ask, one that ends sooner than it did, new allow or ask (an ask can relax an action a pack denies), safety downgrade or new exemption loosens it. So does an unreadable live file. |
| Reinitialize | never |
| Safety level | the new level is `strict` |
| Host mode | the new mode is `block`, or the stored prior mode is looser than the new one |
| `guard.mode` observe | never |
| Packs | the new set enables a superset and disables a subset of the old one |
| Allowlist | entries are only removed |
| Secrets | definitions are only removed. An unreadable prior file counts as loosening. |
| A held key's value | never |
| Egress review | the decision is `deny` |
| Policy ceiling | the new ceiling keeps every deny and ask rule of the current one (same predicate, no weaker verdict) and does not widen `egress.hosts`. A first ceiling tightens; an unreadable current one loosens. |
| Analytics (`analytics.enabled`, `rv analytics on` and `off`) | the new value is off. On asks the owner (Touch ID, or the login password checked by rvd) and is refused without the yes |
| A project's live key (`keys.live`, `rv keys <service> live` and `test`) | the project goes back to the test key. Live asks the owner and is refused without the yes |
| Organization serial accepted | never |

If the write fails after its event was appended, rv appends a copy with
decision `failed` and the reason `write failed; may be partially applied`.
Some writes, such as a file followed by a log line or a chmod, can fail part
way, so the copy does not claim that nothing changed.

Ordering:

- `rv host mode <host> off` records the change before it removes the hooks.
- `rv secrets set` for a new secret and `rv secrets remove` write
  `secrets.json` (and record the change) before they touch the keychain.
- `rv secrets set` on an existing secret records the swap, stores the value,
  and writes the definition (a new expiry or refresh) last. If the swap is
  refused or the store fails, the old value keeps its old expiry. If the definition is then refused, the new
  value keeps the old expiry, which is never later.

So a change that is refused leaves the hooks and keychain as they were.
`rv safety`, `rv host mode`, `rv packs`, `rv policy apply`, `rv egress`,
`rv secrets set|remove|import` and `rv setup --observe` all exit 74 for a
change the log cannot record.

## Residuals

- Only changes made through rv are recorded. An edit to `config.json`,
  `policy.toml` or `secrets.json` made with any other tool goes unrecorded.
  rv sees the result on its next load.
- Three writers change a held key and record nothing: the MCP gateway saving
  and refreshing a server's sign-in, a gateway sign-in whose refresh token the
  provider replaces, and `rv uninstall` clearing what is left.
- A crash between the append and the write leaves an event that records
  intent only: the change it names may never have happened.
- `rvd` records organization bundle transitions it observes while it is
  running. The first bundle state a process loads is its baseline and is not
  recorded, so a bundle removed or swapped while `rvd` is down goes
  unrecorded. A newly accepted serial is still recorded where it is accepted.
- A tightening change made while the log is unavailable can stay unrecorded
  if the late record also fails. The stderr warning says so.
