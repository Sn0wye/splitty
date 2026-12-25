# Splitty — Codebase Context

Shared-expense tracker: groups of people log expenses, split them, and settle up.
Same problem space as Splitwise.

Three deliverables in one repo:

| Path | What |
|---|---|
| `Splitty-API/` | .NET 10 REST API, PostgreSQL, layered solution |
| `Splitty/` | SwiftUI iOS client |
| `web/` | Astro landing page, privacy policy, terms and support, in the app's four languages |
| `docker-compose.yml` | Postgres + API, both on the `postgres_network` bridge |

## Website

`web/` is a static Astro site, built with Bun (`bun run dev`, `bun run build`, `bun run check`).
English sits at the root and the other app languages under `/pt-br`, `/es` and `/fr`; that
mapping is a contract with `Website` in the iOS client, which links Settings and the login
screen to `/privacy`, `/terms` and `/support` in the app's current language. Copy lives in
`web/src/i18n/`, and the phone the landing page draws reuses the iOS catalog's wording. The
legal texts are Markdown in `web/src/legal/<locale>/`, with `{{tokens}}` filled from
`web/src/config.ts` (operator, contact addresses, minimum age, retention periods). Motion
uses the `motion` library with the app's own SwiftUI spring values converted
(`web/src/scripts/motion.ts`). What App Store Connect's privacy questions should say is in
`docs/app-store-privacy.md`.

## Backend layout

`Splitty.sln` is layered, one project per responsibility. Dependencies point inward:

```
API ──> Service ──> Repository ──> Infrastructure (DbContext)
 │         └───────────────────> Infrastructure (read projections)
 │         │             │
 └─────────┴─────────────┴──────> Domain (entities), DTO
```

| Project | Contains |
|---|---|
| `Splitty.API` | Controllers, `Program.cs` wiring, middleware |
| `Splitty.Service` | Business rules, authorization decisions, read models, the group ledger and its recovery |
| `Splitty.Repository` | EF Core persistence, one repository per aggregate |
| `Splitty.Infrastructure` | `ApplicationDbContext`, migrations |
| `Splitty.Domain` | Entities only, no behavior |
| `Splitty.DTO` | `Request/`, `Response/`, `Internal/` (including the group ledger's values) |
| `Splitty.Background` | `TransactionBackgroundService` — drains the group ledger's queue |
| `Splitty.Seeder` | `DatabaseSeeder` and `SeedCommand`, run via `dotnet run seed` |

Everything is registered scoped in `Program.cs`, interface-first. The group ledger is the
one exception: `AddGroupLedger()` registers it from `Splitty.Service`, because its replay and
its `LedgerRepository` are `internal` and `Program.cs` cannot name them. `LedgerRepository`
is visible only to `Splitty.Service` (`InternalsVisibleTo`), so nothing but the ledger can
mark a group pending or clear it (see Balance recomputation). It also registers the concrete
`GroupLedger`, because the recovery calls `RequeuePendingAsync` and `RequeueLeftBehindAsync`,
which are not on `IGroupLedger`. The recovery is a hosted service in `Splitty.Service`, not in
`Splitty.Background`, because it needs the ledger's internal types. Services and
repositories use **primary constructors** for injection — match that style.

Read services can query `ApplicationDbContext` directly to shape response projections.
`GroupReadModel` owns group and expense responses; `GroupStatsService` owns the stats
read. Group and expense repositories persist writes and load rows needed by mutations
or the balance replay, without loading member or user graphs for response mapping.

## Domain model

`User`, `Group`, `GroupMembership`, `Expense`, `ExpenseSplit`, `DeletedClientId`, `Balance`.

- A `Group` has many `GroupMembership` rows. Membership is the *only* access control in
  the system — see below.
- An `Expense` has one payer (`PaidBy`) and many `ExpenseSplit` rows, one per participant.
- `ExpenseType` is `Expense` or `Payment`; settlements are recorded as `Payment`.
- `Balance` is a **pairwise, per-group** row: `(UserId, PeerId, GroupId, Amount)`. Each
  debt is stored twice, once from each side, with opposite signs. These rows are internal
  bookkeeping; clients receive simplified debts.

**Split mode** is `Expense.SplitMode` — `equal`, `custom`, or `percentage` — stored on the
row so reopening an expense recovers how it was divided instead of inferring it from the
amounts. It is **descriptive, not authoritative**: nothing server-side derives an amount
from it, so a percentage expense whose shares do not divide evenly is still accepted and
the client keeps ownership of where the remainder cent lands. Per-split shares live in
`ExpenseSplit.Percentage`, in percent units, non-null on every row of a `percentage`
expense and null everywhere else — percentages sent under any other mode are nulled on
write rather than refused. The column is nullable because a settlement has no mode; the
service is what keeps it non-null for every `Type = Expense` row. Splits and mode are one
fact, so an update sending `Splits` must send `SplitMode` too. The server owns split
identity: an update sending `Splits` deletes the expense's rows and inserts new ones, and
a split `id` in the request is ignored, so an edit can never re-point another expense's row.

**Category** is `Expense.Category` — one value from a closed, server-defined list, stored as
text, `NOT NULL`, defaulting to `general`. It is descriptive: no amount, balance, or invariant
reads it. A settlement holds `payment`, a value no expense may take and the picker never
offers, so every row has a category and the client derives its glyph and tint from that alone.
The expense routes refuse `payment` with a `400`; the settlement routes coerce whatever they
are sent to `payment`. Adding a value is cheap, renaming one is a data migration. See
`docs/adr/0002-expense-categories-are-a-closed-text-list.md`.

**Expense date** is `Expense.Date`, nullable, client-supplied, and may be in the future.
`CreatedAt` next to it is the audit timestamp — server-set, never accepted from a client.
Rows predating the column have no `Date`, so every reader that orders or groups expenses uses
`Date ?? CreatedAt`, newest first. Expense and settlement creation both accept a date. On an
update, an omitted or null date leaves the stored date unchanged.

**Group last activity** is `lastActivityAt` on every group read: the newest row's
`Date ?? CreatedAt`, settlements included, and null for a group with no rows. The Groups list
orders by it, then by the groups opened this launch, then by `CreatedAt`.

**Text limits** are the column lengths in `TextLimits`, which the schema and the services both
read: group name 100, group description 500, expense description 500, time zone 64, user name
255 (a profile edit allows 60). They count Unicode code points, as Postgres does, not UTF-16
units. Longer text is refused with a `400` and never cut, because the client retries a `500`
and would hold up the offline writes queued after it. Text with U+0000, which Postgres cannot
hold, is refused the same way. Sign-up is the exception: nobody signing up can change what
Google sent, so the name is cut to fit and a picture URL over 255 is dropped.

**Settlements are mutated through `/group/{groupId}/settlements/{expenseId}`**, never through
the expense routes, even though a settlement is an `Expense` row. The expense `PUT`/`DELETE`
refuse `Payment` rows rather than branching on `Type`. The settlement edit rebuilds both
splits from the new amount and re-applies the cap of invariant 5 with the settlement's *own*
contribution excluded — the rows already count it, so a cap read raw would reject even
re-saving the amount already there. See
`docs/adr/0001-settlements-have-their-own-routes.md`.

Deletion is immediate and permanent, with no history or restore. Any member may delete any
expense or settlement, just as any member may edit one. If a settlement has already paid
against an expense, deleting that expense deliberately leaves the payment in place and
reverses the debt so the group can settle it in the other direction.

**Offline writes** rely on three columns on `Expense`. `ClientId` is the id the creating
client gave the row, unique per group; a create or settle resent with it answers with the
row its first send made and adds nothing. `Version` starts at 1 and goes up on every edit;
an edit that sends `baseVersion` is refused with `409 version_conflict`, carrying the current
row, when the row has moved on. `LastOpId` is the id of the last edit applied, so an edit
resent with the same `opId` answers with the row instead of a conflict with itself. A write
may also send the group `currency` it believed in, refused with `409 currency_changed` when
the group has since been relabelled (ADR 0007). A delete never sends a version: **a delete
wins over any edit**, and an edit of a deleted row is a `404`. It wins over its create too: the
`ClientId` of a deleted row stays in `DeletedClientId`, and a create or settle resent with it is a
`409 version_conflict` without a row. Everything else lives on the row, in the save that writes
it: see `docs/adr/0008-offline-writes.md`.

`Group` has a `ClientId` too, unique per creator, so a group create may be resent the same way.
A **repeating expense** may not start before today, unless its create carries a `clientId`: then
it was made offline, may be up to 30 days late, and adds the repeats due since with it. Past
that it is a `400 repeat_starts_too_early`.

**Settle direction** is either way, recorded by anyone. `POST /settle` takes `fromUserId` and
`toUserId` and records one member paying another; the caller need not be either. `withUserId`
alone, the shape older clients send, still means the caller paid. The app offers the two
sides: a net debtor records "I paid", a net creditor records "I was paid". There is no
counterparty confirmation and no record of who entered a payment. It answers with the
settlement it recorded, like an expense create; so does a settlement edit. See
`docs/adr/0010-any-member-records-a-payment-either-way.md`.

Entities use `[Table("Name")]` (singular, PascalCase — so do the Postgres tables),
`[DatabaseGenerated(Identity)]` int keys, and `[JsonIgnore]` on back-references to stop
serialization cycles. Group and expense routes return explicit response types shaped by
`GroupReadModel`, using untracked scalar projections and the shared avatar resolver. Entity
properties are not part of those API contracts. Group nets are aggregated in the database
over only the caller's pairwise rows; members are projected separately from balances.

### Invariants

These are the rules the domain actually depends on:

1. **Group balances sum to zero.** Every expense creates equal and opposite `Balance`
   rows. Anything that removes a participant with a nonzero balance breaks this and
   silently loses money — which is why member removal is gated on a zero balance.
2. **Membership is the authorization boundary.** There are no roles. `Group.CreatedBy`
   records who created the group and grants nothing. Every group member can do everything
   — edit others' expenses, settle, invite, remove settled members. This is deliberate,
   and matches Splitwise's stated position that anyone involved should be able to correct
   mistakes.
3. **Every group sub-resource checks membership.** Controller actions under
   `/group/{groupId}/...` call `groupService.IsMemberAsync(...)` and return `Forbid()`.
   Adding an endpoint without that check is the failure mode to watch for.
   A deleted user's **tombstone** fails `IsMemberAsync` even while its membership row
   remains; see Closing an account.
4. **The balance replay has exactly one caller: the group ledger.** It is what makes
   duplicate pairwise rows impossible without a unique index on `(UserId, PeerId, GroupId)`,
   so a second call site would reintroduce the duplicates silently. Visibility enforces it:
   the replay is `internal` to `Splitty.Service` and reached only through `GroupLedger`,
   which runs it only for a message the background worker hands it. The one exception is
   the test project, which `InternalsVisibleTo` lets wrap the replay step to hold or fail
   it; no production code can. Request a recomputation, never perform one. Each API host has
   its own worker, so a replay also holds a database lock on its group from before it reads
   the rows until it commits. Two hosts, as during a deploy, replay one group in turn.
5. **Settlements are capped at the smaller of the payer's net debt and the payee's net credit
   in that group**, whoever records them. Both positions are read from the money rows, with
   the replay's own aggregate query and `LedgerCore`, not from the stored balances or the
   suggested pairs, so a pending group has a real cap. Nothing is written, so the replay keeps its single caller
   (invariant 4). Members can pay a net creditor without having shared an expense. Editing
   excludes the payment's own contribution from both positions. Over the cap is a
   `400 settlement_exceeds_cap` carrying `cap`. See
   `docs/adr/0009-the-settlement-cap-reads-the-rows.md`.

## Language

Terms that mean something specific here, and the words to avoid for them.

**Simplified debt**:
A directed amount from one debtor to one creditor within a group. Greedy matching of the
largest net debtor and creditor, with user-id tie breaks, produces at most members minus one
payments. This is the only debt representation clients receive; it is deterministic, but
is not guaranteed to use the mathematical minimum number of payments. A settled group has
no simplified debts. See `docs/adr/0003-debts-are-simplified.md`.

**Settlement**:
A repayment recorded between two members, stored as an `Expense` with `Type = Payment`.
The code and API call it a settlement; on screen it is always a **payment**.
_Avoid_: refund, transfer, payback

**Tombstone**:
The row a deleted **User** becomes: named `[removed]`, no email, no avatar. It exists only
so shared history and unsettled balances still point at someone, and it is not a member for
any other purpose.
_Avoid_: deleted user (when meaning the row), ghost

**Live**:
A user with neither `DeactivatedAt` nor `DeletedAt` set. Only a live user's token is
accepted.

**Participant**:
A member carrying a split row on an expense. Distinct from the payer, who need not be one.
_Avoid_: member (when talking about a single expense)

**Split mode**:
How the per-user amounts were derived: *equal*, *custom*, or *percentage*. Stored on the
expense, so reopening one recovers it rather than inferring it.
_Avoid_: split type, division method

**Custom split**:
Per-person amounts typed by hand, which must sum exactly to the total.
_Avoid_: exact split, manual mode

**Category**:
What an expense was for, chosen by the user from a fixed list. Leaves are grouped under
headings (Food and drink, Transportation, …) for display only; the heading is never stored.
`general` means nobody chose. `payment` is the category every settlement carries.
_Avoid_: tag, label, type (`ExpenseType` already owns "type")

**Recurring expense**:
A rule that adds an ordinary expense to a group each time it comes due, weekly, fortnightly,
monthly, or yearly from a start date of today or later, until it is stopped or reaches its end.
An end is optional: the last day an installment may be due (`EndsOn`), never before the start.
A "this and following" edit can change it, add it, or clear it (`endsNever`), and a new start
does not move it. Editing from a day a shorter month cut short (30 September for the 31st)
keeps the start and so the 31st, unless the edit changes the date or the frequency. Once the
last due day on or before the end has been added, the recurring
expense is **finished**: it adds nothing more and leaves the Plans list, but its row stays,
because its installments are numbered from it. Creating one
adds its first expense at once, on the start date; after that, nothing is added before it is
due. Each added expense is a normal expense. It comes due at local midnight in the zone it
was created in, or the zone sent with its latest "this and following" edit; a new zone keeps
that expense and the following ones on their days, and earlier ones keep their dates. A later
edit from one of those earlier ones starts from the day it came due on, whatever day its date
is in the new zone.
Editing or deleting one asks whether the change applies to that expense only, or to it and
every one after it. Participants are fixed: someone who joins later is not included until
the recurring expense is edited. It ends when its payer or anyone in its split leaves, is
removed, or deletes their account; deactivating does not end it. Only expenses recur, never
settlements.
_Avoid_: subscription, template, schedule, series, occurrence, revision

**Installment**:
One of the expenses a recurring expense with an end adds, numbered n of total. Both come
from the rows that exist: n is 1 plus the linked expenses dated before it (`Date ??
CreatedAt`, ties by id), and the total is the linked expenses plus the due days after
`AddedThrough` up to the end. Deleting one on its own lowers both. A recurring expense with
no end has no installments, only expenses. "After N times" is a client idea: the app sends the
Nth due day as the end.
_Avoid_: payment (a settlement), part

**Group spend**:
The sum of a group's expense totals, each at its full amount. Settlements are not spend and
never count toward it.
_Avoid_: spending, total cost

**Paid**:
What a member put up as the payer of expenses — money that left their pocket, regardless of
who it was for.
_Avoid_: spent, contributed, contribution

**Share**:
A member's split amount on an expense — what the expense cost *them*. Only expenses the member
has a split in count toward it, and settlements never do. "Mine" on screen means share, never
paid.
_Avoid_: portion, cut, my spending, cost

**Peer**:
A member of a group you are also in, seen from your side. Already the domain word — it is
the `Balance.PeerId` column.
_Avoid_: friend, contact, counterparty

## Balance recomputation

Balances are **derived state, recomputed wholesale** — never incrementally patched.

One module owns this: the **group ledger** (`IGroupLedger`, `GroupLedger` in
`Splitty.Service`). It requests recomputations, handles the queued ones, replays groups,
reads pending state and the settlement cap, and re-requests groups left pending. The
replay sums every expense and payment split into pairwise positions with one aggregate
query, then `LedgerCore` — pure, keyed by any member identity — turns those into pairwise
balances, nets, simplified debts and settlement caps. The replay inserts new pairs, updates
changed ones and zeroes pairs that disappeared, replaces the simplified debts and clears
the pending flag, **all in one transaction**. It's idempotent by construction; a replay
that throws leaves the group pending with nothing written, and is retried.

It runs asynchronously. Money writes request a recomputation instead of performing one, and
the request belongs to the write itself: `ExpenseService` (create, update, delete),
`BalanceService` (settle, edit and delete a settlement) and recurring expense catch-up hand
their save to the ledger, so a controller or any other caller cannot persist money and forget
the recomputation. A rejected write requests nothing:

```csharp
await groupLedger.WriteAsync(groupId, () => expenseRepository.UpdateAsync(expense));
```

It runs the save, then marks the group pending, bumping `Group.BalancesPendingGeneration` in the
same statement, and commits both together. So a host that dies at any point leaves either
nothing, or a pending group that another host picks up. Only then does it queue a message
carrying the new generation, since the worker would skip a generation it cannot see yet. The
summary-refresh route and the seeder change no rows through it, so they call
`RequestRecomputationAsync`, which marks and queues without a save. The queue is an
unbounded single-reader channel; `TransactionBackgroundService` is a thin loop that hands
each message to the ledger in a fresh scope, logs a failure without stopping, and signals
every message it read, skipped ones included.

So **balances are eventually consistent** — right after creating an expense, a read may
still return pre-expense numbers. The client must not assume a write is immediately
reflected. A group's net balance is the sum of the signed-in member's pairwise `Balance`
rows; the groups list totals those group nets per currency (ADR 0007).

`Group.BalancesPending`, surfaced as `balancesPending` on the summary response, says a
recomputation is outstanding, including simplified debts. The summary serves the whole
group's stored simplified debts. Pending figures may be stale. Settlements are not refused for it: their cap reads the rows (invariant 5).
The flag is eventually consistent, not a lock or transaction barrier. The summary reads it
through the ledger before the debts, so a replay landing between the reads reports fresh
figures as pending rather than stale ones as settled.

**Superseded requests are skipped.** A queued message whose generation is behind the
group's was overtaken by a newer write whose own message is queued, so it does not replay.
A burst of writes therefore costs the replay already running plus one, and the flag clears
only when a replay that saw the latest generation finishes: its clear matches only its own
generation. Requesting and the replay's clear are the only writes that touch the flag or
the generation; a group rename sets its name and description in place.

**Failed replays are retried.** The ledger queues the same message again after 1 second, then
2, 4, and so on up to 5 minutes, until it succeeds or a newer write supersedes it. The delay is
spent outside the queue, so other groups are served meanwhile.

**Groups left behind are picked up.** The queue and the retries live in memory and end with
their host. A host requests every pending group when it starts. While it runs, it looks every 30
seconds for groups that have stayed at one pending generation since the last look, and queues
those it has not queued itself. So a group another host left behind settles within about a
minute. It is a message like any other, so the replay keeps its single caller (invariant 4).

## Group stats

`GET /group/{groupId}/stats?from=&to=&tz=` answers group spend and the caller's share for a
range, per category, each with its five largest expenses. The iOS app no longer calls it: it
computes the same figures from the rows on the device (`GroupStats(rows:userId:query:)`) so
Charts works offline and counts unsent writes. The two must agree, so a change to these rules
is made in both; older versions of the app still use the route. It reads
the `Type = Expense` rows directly, never `Balance`, so it is current the moment an expense
is saved and ignores `BalancesPending`.

The range is `[from, to)` between local midnights in `tz`, an IANA zone id the client must
send. Rows are filed by `Date ?? CreatedAt`, like the expense list. Either bound may be
omitted; omitting both is all time, future-dated rows included. A midnight skipped by a
daylight-saving jump resolves to the first instant after it. The server has no named
ranges — "this month" is two dates the client computes in its own zone.

Categories are returned per leaf, not per heading, so regrouping leaves is a client-only
change. The five-per-category cap is exactly enough for the client to derive the top five
overall or under any heading.

## Plans

`GET /group/{groupId}/recurring` answers the Plans screen's Installments section: the group's
active recurring expenses (neither finished nor stopped), soonest due first, each with its
frequency, `nextDueOn`, `endsOn`, and `progress { added, total }`, where `total` is null for
one with no end. Members only (invariant 3). It does not catch up: only `GET group` does
(ADR 0006), and the app opens the group before Plans. The app keeps the last answer per group
and shows it, with unsent writes applied, when the read fails.

## Auth

Sign-in is OAuth only. There is no password anywhere in the system: no `User.Password`
column, no hasher, no `/auth/register` and no `/auth/login`.

```
iOS gets result.serverAuthCode from the Google Sign-In SDK
  → POST /oauth/google { authCode }
API exchanges it at oauth2.googleapis.com/token with the *Web* client id + secret
  → validates the returned id_token
  → upserts User + OAuthAccount
  → starts a refresh token family
  → 200 { token, refreshToken, user }
    or 401 when Google refuses the code, 503 when Google fails or cannot be reached

POST /auth/refresh { refreshToken }
  → revokes the presented row, inserts its replacement in the same family
  → 200 { token, refreshToken }   or 401 for unknown, expired, revoked or reused,
    503 when another request changed the family first

POST /auth/logout { refreshToken }
  → revokes the token's whole family
  → 204, for any token or none
```

The app never holds the client secret and never sees a Google access or refresh token —
only a one-time code, then a Splitty access token and refresh token. `IGoogleTokenExchanger` is the only component
that talks to Google over the network, which is what makes `OAuthService` testable.

`OAuthAccount` holds one provider identity: `(Provider, Subject)` unique, plus the email
**as the provider sent it**, denormalized so linking bugs are answerable. `User.Email`
stays canonical. `Subject` is the identity, not the email.

**Linking rule.** An unseen subject whose email matches an existing user links to that
user *only when the provider reports `email_verified`*. An unverified match is rejected
outright — it is an account-takeover path, not a nicety. (`User.Email` is uniquely
indexed, so an unverified collision cannot fall back to a second user either.)

`Name` and `AvatarUrl` come from the Google payload **once, at user creation**. They are
never overwritten on later sign-ins, or an in-app rename would silently revert. `Name` is
editable through `PATCH /profile`; `AvatarUrl` is provider-owned and is not.

**Access token**:
The Splitty JWT, sent as `Authorization: Bearer`. Lives `Jwt:AccessTokenMinutes`
(default 15) and cannot be revoked, which is why it is short. `LoginResponse` still calls
it `token`.

**Refresh token**:
An opaque credential (32 random bytes, base64url) traded at `POST /auth/refresh` for a new
access token and a new refresh token. Each one is used once, unless the answer was lost (see
Reuse detection). Stored only as a SHA-256 hash in
`RefreshToken`; the raw value is never stored or logged. Expires after
`Jwt:RefreshTokenDays` (default 90) without a refresh, and each refresh starts that window
again. The client never reads the expiry.
_Avoid_: session token, long-lived token

**Family**:
The chain of refresh tokens from one sign-in on one device. Each sign-in starts a family
and each rotation adds a row to it. Logout revokes the family, so signing out on one device
leaves the others signed in.
_Avoid_: session

**Reuse detection.** Presenting a refresh token that was already revoked revokes every live
row in its family, then 401s. The exception is a **lost answer**: a token rotated in the last 30
days whose replacement nobody used gets a new pair, and that replacement is revoked. Of two
concurrent refreshes in one family only one wins; the other changes nothing and answers 503, so
the client sends it again. Unknown, expired, revoked and reused
tokens all get the same 401 message; logout answers 204 for any token, or none. See
`docs/adr/0005-short-access-tokens-with-rotating-refresh-tokens.md`.

`OAuthService` and the dev login both call `IRefreshTokenService.IssueAsync`, so every way
in returns a refresh token. Closing an account ends its refresh tokens too (see Closing an
account): deactivation revokes them, and deletion deletes the rows, because a tombstone
keeps the `User` row and the cascade never fires. Refresh also refuses a user who is not
live.

## Profiles and avatars

`/profile` is the one resource for reading and editing a user. There is no `GET /auth`.

```
GET   /profile                    the signed-in user
PATCH /profile                    partial update: name, avatarKey
GET   /profile/{userId}           a peer — 404 unless a group is shared
POST  /profile/avatar/upload-url  a presigned PUT slot
POST  /profile/deactivate         switch the account off (see Closing an account)
DELETE /profile                   delete the account (see Closing an account)
```

The first four return or accept `ProfileResponse`, a DTO rather than the `User` entity, so
adding a column is not automatically an API change. The peer read is gated on **sharing a
group** and 404s otherwise — membership is the only authorization boundary in the system,
and a 403 would confirm the account exists.

`PATCH` is partial by construction. `Patch<T>` (`Splitty.DTO/Json`) distinguishes an
absent property from an explicit `null`; a plain nullable would collapse the two and make
every omitted field a clear. An explicit `"avatarKey": null` removes the uploaded image.
Names are trimmed, non-empty, capped at 60 characters, and **not unique**.

**Avatar resolution**, in order: the uploaded object → the provider's `AvatarUrl` when
non-empty → a generated DiceBear URL. The client is never told which one it got.

Two columns carry this. `AvatarUrl` still holds the provider's picture, written once.
`AvatarKey` holds the **key** of the uploaded object, not an absolute URL, so the storage
host can move without rewriting rows. **The generated default is computed, never stored** —
a stored default is a stored default forever, so the rows that predate avatars fix
themselves and a later move off DiceBear needs no backfill. Seeded on the **user id**,
never the email: the seed is rendered verbatim in every peer's client. The hosted DiceBear
API routes on the major version only (`11.x`; `11.0` is a 404), so an exact minor cannot
be pinned.

**Upload flow.** The client asks for a URL, PUTs the image straight to R2, then sends the
key back. The bytes never pass through the API, so there is no request-size configuration
or streaming code here. On commit the API confirms the object exists, is under 2 MB and is
`image/jpeg`, and that the key carries the caller's own `avatars/{userId}/` prefix —
without that last check a user could point their row at someone else's object. The
previous object is then deleted **best effort**: a failed delete is logged, not fatal.
Keys contain a fresh UUID, so a committed URL is permanently cacheable.

`IAvatarStorage` is the only component that talks to Cloudflare, the way
`IGoogleTokenExchanger` is the only one that talks to Google — that is what keeps
`ProfileService` testable. It is implemented with `AWSSDK.S3` against R2's S3-compatible
endpoint; hand-rolling SigV4 reimplements a solved problem. Size and type are enforced on
commit rather than in the signature because an S3 presigned PUT cannot bound a body whose
length is unknown at signing time.

`POST /auth/dev-login { email }` mints an access token and a refresh token for a seeded user
with no credential. It
exists only when the host is Development — `Program.cs` strips `DevAuthController` from
the application model otherwise, so the route 404s rather than 401s.

JWT bearer, HMAC-SHA256, issued by `JwtTokenIssuer.Issue`. Expiry is
`Jwt:AccessTokenMinutes`, default 15, validated with a 30-second clock skew; the 5-minute
default would add a third to the lifetime. Renewal is the refresh token's job (see Auth).

Claims: `NameIdentifier` = user id, `Name` = display name, `Email`, `Sub` = email,
`token_version` = `User.TokenVersion` (absent on older tokens, read as 0).

**A token is accepted only while its user is live.** `OnTokenValidated` loads the user
named by `NameIdentifier` on every request and fails authentication when the user is
missing, deactivated, deleted, or carries a different `TokenVersion`. The failure goes
through `OnChallenge`, so the client sees the same JSON 401 as a missing token.

**Use `ClaimTypes.NameIdentifier` for identity.** `Name` is the display name and is not
unique. Controllers read it as:

```csharp
var userId = User.FindFirstValue(ClaimTypes.NameIdentifier);
if (userId is null) return Unauthorized();
```

Controllers are `[Authorize]` at class level; anonymous endpoints must opt out explicitly.

### Secrets

`Jwt__SecretKey`, `Google__ClientId`, `Google__ClientSecret` and the five `R2__*` keys
(`AccountId`, `AccessKeyId`, `SecretAccessKey`, `BucketName`, `PublicBaseUrl`) come from `Splitty-API/.env`
(gitignored; `.env.example` is the template). ASP.NET maps the double underscore to a
config section. `appsettings.json` keeps `""` placeholders and is a schema, not a config.

Each section binds to an options class (`JwtOptions`, `GoogleOptions`, `R2Options`) that is
validated with `ValidateOnStart`, so a bad value fails the boot, not the first request.
`Jwt:SecretKey` is required in every environment and must be at least 32 characters.
Google and R2 are required only outside Development. Nothing reads configuration in
top-level `Program.cs` code: options and the connection string are resolved after the
host is built, so the test host's in-memory settings are what the app sees.

`R2__PublicBaseUrl` is the host that **serves** the images — a custom domain bound to the
bucket. It is not the `<AccountId>.r2.cloudflarestorage.com` S3 API endpoint, which the
SDK signs against and which is not publicly readable, and not the `r2.dev` subdomain,
which Cloudflare rate-limits and documents as unsuitable for production.

Compose passes the file through `env_file:`. Running the API directly, `DotEnvFile` finds
the nearest `.env` above the working directory and loads it before configuration is
built; variables already set in the environment win:

```bash
dotnet run --project Splitty-API/Splitty.API
```

The test suite needs no `.env`: `ApiFactory` supplies its own settings.

The connection string stays in `appsettings.json` — `splitty/splitty` against a local
container is not a secret.

## Closing an account

Two actions, both on `/profile`, following Splitwise. See
`docs/adr/0004-account-closure.md`.

```
POST   /profile/deactivate   204  reversible: sessions end, everything else stays
DELETE /profile              204  irreversible and immediate: the user becomes a tombstone
```

A user is **live** when `DeactivatedAt` and `DeletedAt` are both null. Both actions end
every session at once, through the per-request lookup described under Auth.

**Deactivation** sets `DeactivatedAt`, bumps `TokenVersion` and revokes every refresh
token, nothing else. A
deactivated user is a member for every purpose, including as payer or participant on new
expenses, and other members see them as before. Signing in again with Google, by subject
or by verified-email link, clears `DeactivatedAt` and lands on the same user. The bumped
version and the revoked refresh tokens are what keep the pre-deactivation sessions dead
after that. Deactivated accounts
are never purged.

**Deletion** cannot be a hard delete: `Expense.PaidBy` is `Restrict`, and the `Cascade` on
`ExpenseSplit.UserId` would leave expenses whose splits no longer sum to their total.
First, as leaving does, it runs recurring expense catch-up in each of the user's groups, so
a repeat that came due is added before the zero-net read. A group that gains one is then
pending, and step 4 keeps the membership. `UserRepository.TombstoneAsync` then runs one
transaction that:

1. rewrites the user as `Name = "[removed]"`, `Email = ""`, `AvatarUrl = ""`,
   `AvatarKey = null`, `DeletedAt = now`;
2. deletes every `OAuthAccount` of the user, so the same Google account signs in as a
   fresh user, and every `RefreshToken`;
3. deletes every recurring expense the user pays for or appears in the split template of,
   so nothing new is ever billed to the tombstone;
4. drops each membership whose group is not `BalancesPending` and whose net is exactly
   zero, and keeps the rest on the tombstone so invariant 1 holds (a pending group's
   stored net may be stale);
5. deletes every group of the user's left with no live member.

No recomputation is requested beyond catch-up's own: the replay reads splits, not
memberships. After the
commit, `IAvatarStorage.DeleteUserObjectsAsync` removes everything under
`avatars/{userId}/`, best effort and logged on failure.

`User.Email` is uniquely indexed only where `DeletedAt IS NULL`, so tombstones can share
the empty string and a deleted user's address is free to sign up again.

**Tombstones and membership.** `IsMemberAsync` requires the member's user to be live, so
expense create and update refuse a tombstone as payer or participant (403). Settling reads
the membership row directly, so a tombstone can be either side of a payment: a debtor can
still pay a deleted creditor, and a creditor can record being paid by a deleted debtor.
Member removal also reads the row, so any member can remove a settled tombstone through the existing
zero-balance route. Member counts (the empty-group check on leave or removal, and the invite
preview) count only live members, so the last live member leaving deletes a group of
tombstones. Projections need no change: they read the stored `[removed]` name and
empty email, and the client renders that exact name as "Removed member". `PATCH /profile`
refuses the exact name `[removed]` so a live user cannot pose as one.

A deleted user cannot reach the route again. A deactivated user who wants deletion signs
in first, which reactivates them.

Accepted race: an expense involving the user added between the zero-net read and the commit
can leave a nonzero balance on a dropped membership. Member removal has the same window.

## Errors

Two coexisting styles:

- **Return `ActionResult` directly** for expected outcomes — `BadRequest`, `Unauthorized`,
  `Forbid`, `NotFound`, `Conflict`. Preferred for new code; the status code is explicit.
- **Throw and let middleware map it.** `GlobalExceptionHandlingMiddleware` maps
  `RequestRefusedException` → 400, `ArgumentException` → 400, `KeyNotFoundException`
  → 404, `UnauthorizedAccessException` → 403, a database that cannot be reached or that
  failed in a way a retry can fix → 503, everything else → 500, all as `ErrorResponse`.

A plain `InvalidOperationException` is a 500. EF Core throws one around every connection
failure, so never throw it to refuse a request: the client would send that request again
for good. A `400` is final to the client and a 5xx is not (ADR 0008).

Enums serialize as snake_case strings (`JsonStringEnumConverter` in `Program.cs`).

`ErrorResponse.code` is set only where a client must tell refusals with the same status
apart: leaving or removing a member answers 409 with `outstanding_balance` or
`balances_pending`; a stale edit answers 409 `version_conflict` with the current row in
`expense`, and a create sent again after its row was deleted answers the same without one; a write in a currency the group no longer has answers 409 `currency_changed`; a
settlement over the cap answers 400 `settlement_exceeds_cap` with the cap in `cap`. Services
raise the coded refusals as `RefusalException`, which the middleware maps. Branch on the code,
never on `message`, which is English prose. Every other error omits the key.

A request model validation refuses (`InvalidRequest`) is an `ErrorResponse` too, with the
messages for each field in `errors`, which older app versions read.

Every response carries an `X-Trace-Id` header, the request's `TraceIdentifier`. Errors from
the middleware also put it in `ErrorResponse.traceId`. It is the `RequestId` property on that
request's log events in Seq.

## Health and logs

- `/healthz/livez` runs no check: the process answers. The Dockerfile's `HEALTHCHECK` requests
  it through `dotnet Splitty.API.dll healthcheck`, since the chiseled image has no shell or curl,
  so a wedged container restarts and a database outage does not.
- `/healthz/readyz` also needs Postgres (`AddDbContextCheck`). 503 when a check fails. Point
  external uptime monitors here.
- Both are anonymous and answer plain text (`Healthy`, `Unhealthy`), never exception detail.
- **Seq** receives every `ILogger` event when `Seq__ServerUrl` and `Seq__ApiKey` are set, which
  is in production only (Coolify). The key is ingest-only and stamps `Application=Splitty`
  and `Environment=Production`. Unset, the API logs to the console alone.
- The exception middleware logs only its 500 and 503 answers. The mapped 4xx exceptions are
  refusals the service meant to make.
- `POST /client-reports` takes crashes, hangs and non-fatal errors from the iOS app and logs
  them, crashes and hangs at Error, the rest at Warning. It stores nothing. It is anonymous,
  because a crash can come before sign-in, and rate-limited to 30 a minute per user, with all
  anonymous callers sharing one bucket. The app reports through the API so that no Seq key
  ships in the binary.
- **iOS side:** `ClientReporter`, in Release builds only. MetricKit hands over crash and hang
  diagnostics on a later launch, with unsymbolicated stacks; symbolicate them against the
  archive's dSYM. `APITransport.decode` also reports 5xx responses, with their `X-Trace-Id`,
  and decoding failures, once per route per session. Reports are sent anonymously and wait in
  Application Support until the API accepts them. The privacy manifest declares crash,
  performance and diagnostic data as not linked to the user.

## iOS client

SwiftUI, `Views/` + `ViewModels/` + `Components/`, no third-party dependencies.

- `APIClient` — one shared instance (tests build their own), one generic
  `request<T: Codable>` method, attaches the `Bearer` access token. On a 401 it refreshes
  once and retries once; a second 401 is final. The sign-in, `/auth/refresh` and
  `/auth/logout` calls live on it rather than in a service, because it owns the
  credentials. Logout clears them at once and revokes the refresh token at `/auth/logout` as
  best effort. Built on `APITransport` (builds, sends and decodes requests) and
  `TokenRefresher`.
- `TokenRefresher` — owns the stored credentials. Refreshes before a request when the access
  token's `exp` is within 60 seconds. One refresh runs at a time and concurrent callers await
  it, because of two refreshes with the same token only one gets a pair. Only a 401 from
  `/auth/refresh` clears the credentials and posts `.unauthorizedError`; a network failure or
  5xx keeps them.
- `CredentialStore` — saves, loads and clears `Credentials`, the access and refresh token as
  one pair. **Signed in** means a refresh token is stored; the client never signs out on the
  access token's `exp`. The Keychain implementation holds both in one item (service
  `com.splitty.app`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
- `Services/*Service.swift` — thin wrappers over `APIClient`, async/await only. There are
  no completion-handler variants; views call the async methods from `.task` / `Task`. New
  endpoints go in a service and call `APIClient.request` directly rather than adding another
  pass-through method to the client.
- `AuthenticationManager.currentUser` is the signed-in `User`: set from the sign-in response,
  and fetched once on a cold launch that restored a stored refresh token. Everything that says
  "you" reads it. A name or photo not sent yet is laid over the server's copy (`serverUser`),
  so it shows everywhere at once. The last profile the server gave is kept in `LocalStore` per user, shown on
  the next launch until a read replaces it, and removed on sign-out. With none kept, it is
  filled from the stored access token's claims (id, name, email). A read that fails for want
  of a network is tried again when the app returns to the foreground. The profile route is
  `GET /profile`.
- **Group sessions** — a single observable session owns each group's snapshot and commands.
  Up to eight recently opened sessions live above the tab switch; reopening one shows cached
  data while a fresh read runs. A read that returns the rows already shown publishes
  nothing; one that differs updates the changed rows in place under one `.snappy` animation. The store is the only owner of the current group and persists
  it per signed-in user. A leave the server confirmed, or losing access, removes that session
  and its saved copy; a leave still queued only hides the group. Sign-out clears all
  sessions. Money writes and deletes route to any cached session, including one that isn't
  current. With no session, the next open reads fresh. Group cards use a session's live net
  and pending state when available, and the server's list value otherwise. One pending-balance
  watcher per session supplies the header, Balances and Settle-up with the same summary and
  pending status. The session also decides whether a saved settle-up payment is new or edited,
  when settle-up forces a fresh summary, and what a delete's outcome is.
- **Offline** — see `docs/adr/0008-offline-writes.md`. `LocalStore` (SQLite through the system
  `libsqlite3`, in Application Support, excluded from backup) keeps, per signed-in user, the
  groups list, their profile, each group's last snapshot (group, expenses, summary) and last
  Plans answer, and the **outbox**: writes made on this device that the server has not
  confirmed. A session opens on its snapshot and keeps it when a read fails; the groups list
  saves the rows of every group it has no current copy of after it loads (under an hour old, with
  the net and `lastActivityAt` the list shows), reading expenses and summary only, never `GET
  group`, which catches recurring expenses up. `Outbox` sends writes one at a time in the order
  they were made, under the write's id as `clientId` or `opId`, retries network failures with
  backoff and again when the path comes back or the app returns to the foreground. A write the
  server fails on waits alone with the rest of its group; two in a row pause the whole queue. It
  merges a
  write into the last one queued for the same row unless the server may already have that one.
  Expense creates, edits and deletes, "this and following" ones included, and payments, their
  edits and deletes go through it. So do group details, leaving, removing a member, and the
  member's name and photo; those carry no version, and the last write wins. The session
  (`serverGroup`), the groups list and `AuthenticationManager` keep what the server gave, and
  show it through `Outbox.shown`, which skips a write that needs the member. A leave goes after
  everything else queued for its group and waits while any of it needs the member. No write is
  folded into another across a queued change of currency. A new photo is a file under `photos/`
  in the store until it is uploaded. Creating a group and creating an expense that repeats are
  queued as well. A new group has a negative id from `LocalIds`, the counter it shares with
  unsent rows, until the server answers; `Outbox.currentId` turns an id a screen still holds
  into the real one, and `GroupSession.adopt` moves an open session to it. Every other write of
  the group waits for its create. Signing in, invites, joining a group, and deactivating or
  deleting the account need a connection and say so (`L10n.NeedsConnection`).
  `RecurringProjection` works out what a "this and following" write does to the later rows and
  the plans. An edit sends only the field groups the member changed (money, description,
  category, date). A `version_conflict` over other groups is resent against the newer row on
  its own; over the same group, or a write whose row someone deleted, the write keeps a problem and
  waits in **Unsent changes** for the member. `Outbox.saveAsNew` records a deleted row again under
  a new `clientId`, with the changes queued behind it and its repeats. That sheet opens from the group and, for every
  group and the profile, from the groups list. A leave or removal refused for an outstanding
  balance brings the group or the member back with a notice there. A refusal on a write's first send is shown where
  it was made, as before. While writes are queued the header net and the debts are an
  **estimate**: the server's simplified debts give every member's net, each queued write adds
  its change, and `LedgerMath` simplifies them again with the server's greedy order. A confirmed write
  updates the saved copies too, and the group and the list hold that figure until the server's
  own moves. A cold
  launch with no network reads who is signed in from the stored access token's claims, so the
  app opens on that user's copy. A sign-out the member chooses deletes the copy and warns when
  unsent writes would go with it; a sign-out forced by a rejected refresh keeps it. A debug
  build launched with `-SplittyOffline` fails every request as if there were no network.

**Money is integer cents everywhere on the client**, converted to `Double` once at the
request boundary (`Money`). The API validates that splits sum *exactly* to the total against
a `decimal` column, so deriving them in floating point makes that a coin flip. The expense
sheet is built from three pieces: `AmountExpression` (the amount field's state machine, with
chained left-to-right arithmetic and no precedence), `SplitConfiguration` (payer plus an
equal, custom or percentage mode, and the only place remainder cents are distributed — to
the lowest user ids), and `ExpenseFormViewModel`, which holds the two together and decides
when Save is available. A member who would land on zero is *omitted* from the payload, never
sent as `0`.

Equal and percentage splits **derive their amounts from the total on demand**, so moving the
total re-divides them; a custom split keeps the typed amounts and reports the shortfall
instead. `SplitConfiguration(restoredFrom:)` reads the stored mode; `init(inferredFrom:)`
is the fallback for a row that has none — a settlement, a row older than the column, or a
mode this build does not recognise, which decodes as `nil` rather than throwing.

The split screen is a payer row, a mode selector and the member list — **there are no
presets**: with the mode on screen, a preset row that only moves that selector is a second
control for one action. Each mode keeps its own draft (checkbox set, typed amounts, typed
percentages) on `ExpenseFormViewModel` for as long as the *sheet* is open, since the split
screen itself is popped and pushed constantly while composing. A blank amount or percentage
field means "not participating"; the percentage fields use the system `.decimalPad`, not the
calculator pad, which exists for totals summed off a receipt.

The amount field is a real `UITextField` whose `inputView` is the SwiftUI calculator pad
(`AmountInputField`), not a `.decimalPad` with an accessory bar: a real responder is what
gives the field a caret and makes moving focus to the description swap the pad for the system
keyboard. The description field's `inputAccessoryView` carries the expense date picker.

**The API base URL comes from the build configuration, not a literal.** The
`SPLITTY_API_BASE_URL` build setting is substituted into the `SplittyAPIBaseURL` key of
`Info.plist`; `APIConfiguration` validates it (http/https, host present, trailing slash
stripped) and `APIClient` resolves it once at init, then rethrows on every request. Debug points at
`http://localhost:8080`. **Release is deliberately empty**, so a Release build throws
`APIError.missingBaseURL` on the first request rather than silently talking to a
developer's machine — set the setting when there is a real host to point at.

Cleartext is permitted only through an `NSExceptionDomains` entry for `localhost` — ATS
matches domain names, not IP literals, so point the base URL at `localhost` rather than
`127.0.0.1`. There is no `NSAllowsArbitraryLoads`, so a Release build cannot reach an
arbitrary cleartext host.

There is no client method for deleting a group, and no route to call: a group is destroyed
when its last member leaves (`POST /group/{groupId}/leave`).

## Local development

```bash
docker compose up -d                      # Postgres :5432, API :8080
dotnet run --project Splitty-API/Splitty.API
dotnet run --project Splitty-API/Splitty.API seed   # reset, seed, wait for balances, exit
dotnet ef migrations add <Name> --project Splitty-API/Splitty.Infrastructure
```

API listens on `0.0.0.0:8080` (Kestrel config in `appsettings.json`). In Development,
OpenAPI is at `/openapi/v1.json` with Scalar UI at `/scalar`.

### Seeding

The seed command **starts the host** rather than seeding and returning: balances are
written by a hosted service, so a process that enqueued and exited would leave every group
`balancesPending` with no worker to clear it. It seeds, requests one recomputation per
group through `IGroupLedger`, waits until no seeded group is pending, stops the host, and
exits non-zero if that wait times out. The seeder never replays balances itself —
invariant 4.

The data set is **fixed, not random**: eight users across seven groups (two to six
members), about six months of dated rows with monthly bills pinned to calendar days for
the Charts screen, amounts from $4.20 to $2,340, groups where `john@example.com` owes and
groups where he is owed, a pair settled to exactly zero, equal, custom and percentage
splits, one future-dated row, `Payment` rows, and every category at least once.
`SeedData` holds it; `DatabaseSeeder.Validate` rejects a row the API would have refused
from a client, and `ValidateSettlements` rejects a payment larger than the settle bound, computed by
the same `LedgerCore` the API uses, keyed by email.

Re-running is safe because the command **clears the tables it owns first** — every
`User`, `Group`, `Expense`, `ExpenseSplit`, `GroupMembership`, `Invite`, `OAuthAccount` and
`Balance` row, and with `User` every `RefreshToken` by cascade. It is a local development
reset, not an upsert: anything created by hand in the dev database goes with it.

## Known issues

Live problems, not style preferences:

- **The database password is committed.** `appsettings.json` carries the connection
  string in plaintext. Deliberate for the local container; it needs to move before any
  deployment that isn't localhost.

## Invites

`POST /group/{id}/join` is gone. Joining a group requires redeeming an invite code:

```
POST /group/{groupId}/invites             create   (member only)
POST /invite/{code}/accept                redeem   (any authed user, rate limited)
POST /group/{groupId}/leave               self-leave        (net balance must be 0)
DELETE /group/{groupId}/members/{userId}  remove member     (net balance must be 0)
```

- Codes are 6 chars of `A-Z0-9`, stored raw (they must be displayable), unique.
- `ExpiresAt` defaults to 7 days out; a client-requested value is capped at 30 days.
- `MaxUses` null means unlimited. Redemption claims a use with a conditional
  `UPDATE ... WHERE MaxUses IS NULL OR UsedCount < MaxUses`; zero rows affected means
  exhausted. No row locks, no read-then-write race.
- The redeem route takes no `groupId` — the group is derived from the code alone. Two
  sources of truth for the same fact is how the original hole appeared.
- Redemption is guessing-resistant by rate limit, not by code entropy: 10/min per
  `ClaimTypes.NameIdentifier`, `QueueLimit = 0`, 429 on reject. `UseRateLimiter()` must
  stay after `UseAuthentication()` or the partition key is null.
- Removing the last member hard-deletes the group; existing cascades handle children.
- A departed member's `Expense` and `ExpenseSplit` rows are retained and still reference
  them, so `MemberDTO` falls back to `[removed]` for a user with no membership row.

Invites are shared as the bare code only — no web, universal, or custom-scheme links.

Design and full decision record in issue #2. Deferred to phase 2: iOS client support,
invite list + revoke.
