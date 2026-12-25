# Offline writes: client ids, row versions, and a delete that wins

The app is sold for trips, which is exactly when there is no network, yet every write needed
one. The iOS client now keeps each group on disk and queues what the member does while
offline, sending them when the network returns. A write sent hours later, perhaps
twice because an answer was lost, against a row another member has since changed, has to
stay correct. The server makes that possible with three columns on `Expense`, one on `Group`
and a few error codes, and the client decides the rest.

## What the server accepts

- **`ClientId`**, a UUID the client makes before sending a create or a settlement. Unique per
  group, through a partial unique index (`ClientId IS NOT NULL`). A create carrying a stored
  one answers with that row and writes nothing, so resending is always safe. The answer is
  the row as it is now, even if another member edited it since, and it is given before any
  check that might have changed since the first send (membership, currency, the settlement
  cap). Two sends racing each other are settled by the index: the loser saves nothing and
  reads the winner's row. If the row was deleted since, the create is refused (see "A delete
  wins").
- **`ClientId` on a group**, the same idea for `POST /group`: unique per creator, through a
  partial unique index on `(CreatedBy, ClientId)`. A create resent with it answers with the
  group its first send made, as it is now, and makes nothing. The group and its creator's
  membership are one insert, so a resend never finds a group without its member. Group reads
  carry the `clientId`, so a client that lost the answer can tell which group is its own.
- **A repeating expense may start before today when it carries a `ClientId`**, by up to 30 days
  in the zone it was sent with. It was made offline and is late, not mistyped. The repeats due
  since are added at once, once each, and a resend adds nothing (ADR 0006). Without a
  `ClientId` it may still not start before today, so a wrong date from an older app cannot add
  a month of expenses. Either refusal is a `400 repeat_starts_too_early`; the client asks for a
  new start. The end, the splits, the members and the currency are checked as for any create.
- **`Version`**, starting at 1 and going up by one on every edit, including the later rows a
  "this and following" edit rewrites. An edit may send `baseVersion`. If the row has moved on,
  the edit is refused with `409 version_conflict` and the current row in `expense`, so the
  client can merge without another read. `Version` is an EF concurrency token, so two edits
  racing between read and save cannot both win either. A "this and following" edit is refused
  the same way when catch-up adds an expense while it runs (ADR 0006). The row in the answer may
  then be the one the edit was made on, and sending it again works.
- **`LastOpId`**, the `opId` of the last edit applied. An edit resent with the same `opId`
  answers with the row instead of refusing it as a conflict with itself.
- **`currency`** on a write, optional: the group currency the client believed it was writing
  in. Refused with `409 currency_changed` when the group has since been relabelled (ADR 0007),
  because the amounts would silently change meaning.
- **A `400` is final and a 5xx is not.** The client gives a refused write up and sends a failed
  one again, so a database that cannot be reached answers `503`. A write that got a 5xx may
  have been saved, when only the answer to its commit was lost. Sending it again with the same
  `clientId` or `opId` is safe either way.
- `POST /settle` and the settlement edit answer with the row, like the expense routes, so the
  client can match its queued settlement by `clientId` instead of guessing.

## A delete wins

Deletion is permanent and any member may delete anything. When a delete and an edit cross,
the delete wins in both directions. A delete never sends a version, and one that loses the
concurrency race to an edit deletes the row anyway. A "this and following" delete also takes
an expense that catch-up adds while it runs. An edit of a deleted row is a `404`, also when the
delete lands while the edit is being saved. When only the recurring expense is gone and the edited
row is still there, as after a "this and following" delete from a later one, a "this and following"
edit is a `409 version_conflict` with the row.
Two writes that each hold rows the other needs deadlock, and Postgres ends one of them whole: a
delete is then done again, and an edit is refused like any that lost a race. Expense ids are never
reused, so the client reads that `404` as "someone deleted this" and
offers to record its edit as a new expense, which is a new row and not a restore.

**A create sent again after its row was deleted is refused too**, a payment and a repeating
expense included. Otherwise a lost answer would bring back, with its balances, what another
member had deleted. The transaction that deletes a row with a `ClientId` also adds that id to
`DeletedClientId`, one row of a group id and a UUID that goes with the group. A create looks
there when it finds no row, before the checks that might have changed. It looks again after its
own insert, in the same transaction, for a first send and its delete that both landed in
between: the unique index makes the insert wait for a delete still running, so by then the record
is there to see, and the insert is rolled back.

The answer is `409 version_conflict` without an `expense`. The app already reads a version
conflict on a row it cannot find as "someone deleted this": it stops sending, says so, and offers
to save it as a new expense, under a new `clientId`. A `404` or a new code would be final too, but
those builds would show only the message, in English, and offer nothing but to discard it.

Keeping the deleted row itself, marked as deleted, was considered. Every read of money, the
replay, the stats and the settlement cap among them, would then have to leave it out.

Asking the deleting member instead was considered. The question would reach them hours later,
when they no longer remember the row, and an edit made after a delete still loses.

## Why on the row and not in an idempotency table

A generic `Idempotency-Key` table needs an outer transaction around the whole write, message
included. The group ledger queues a message for the worker with every money write. Queued inside
an uncommitted transaction, the worker can read the old generation before the commit, skip the
message as superseded, and leave the group pending with no message of its own. Writing the key
after the commit instead leaves a window where a crash makes the resend look like a conflict with
itself. Columns on the row are written by the save that already exists, so they commit or fail
with the write. Only a deleted row has nothing to keep its id on, so that one id goes to a table,
in the ledger's transaction.

The ledger's own transaction (`WriteAsync`) is not that one. It holds the save and the group's
pending flag, and queues the message after the commit. They must commit together because a resend
is answered with the stored row and writes nothing: a crash between them left the group with old
balances shown as current, and sending the write again did not help. A crash after the commit
leaves a pending group, which every host looks for.

## What the client does

Each signed-in user's groups, rows, last summary and queued writes are stored in SQLite (the
system `libsqlite3`, not a dependency). Writes go out in the order they were made, one at a
time. Queued writes to the same row are merged before they are sent. An edit carries the row
it was made against, so a `version_conflict` is merged by field group (money, description,
category, date) and resent on its own when the groups do not overlap. When they overlap, the
member chooses. (The row in that answer has `type`, `category` and `splitMode` as numbers,
unlike every other route, so the client cannot decode it and reads the group's rows instead.)
Balances shown while writes are queued are an estimate: the server's
simplified debts give every member's net, each queued write adds its change, and the same
greedy simplification runs locally.

A write may only take a later one in while the server certainly does not have it. A resend is
answered with the stored row, so a change folded into a write that had already landed would be
lost without a word. The client therefore marks a write as possibly landed before it sends it,
and clears that only when the failure shows the request never arrived. A later change to such
a write's row is queued behind it instead, and is pointed at the stored id and version once
the first one is answered.

**A "this and following" write is queued with what it does here.** The queue keeps the later
rows as they were and as they will be, worked out on the device the way `RestartFrom` does, so
the timeline, Plans, Charts and the balance estimate follow at once. The server still works
out its own list; an expense that becomes due under new days shows up only after the sync.
Three rules go with it:

- The edit raises `Version` on every row it rewrites. The client counts that in the writes
  queued behind it, or the member's next edit would conflict with their own. An answer more
  than one version ahead also holds someone else's edit, so it is not counted and the next
  write meets it as a conflict.
- The whole edited row is copied onto the later ones, so a `version_conflict` on it is never
  merged unseen: if another member changed any field, the member chooses.
- Another member may have stopped the recurring expense or deleted the first row. A refused
  edit whose row no longer repeats goes out as a plain edit. A delete answered with `404` reads
  the group's rows: nothing left to repeat means a resend of a delete that landed, and
  otherwise the delete carries on from the next row that repeats.

**Reads.** Charts are always computed from the rows on the device, queued writes included, by
the same rules as `GET /group/{id}/stats`. One path gives one answer with and without a
network, where showing the server's figures online would make the numbers move when a write
syncs. The last Plans answer and the member's own profile are kept on disk and shown until a
read succeeds.

**Group details, leaving, removing a member and the profile are queued too.** None of them
carries a version or a client id. The server applies each one as it stands, so sending it
twice does no harm, and the last write wins. A group edit sends only the fields the member
changed. What the app shows is the last copy the server gave with the queued changes laid on
top; a write that needs the member is left out of that, so a refused change disappears on its
own. The rules:

- **The currency keeps its place in the queue.** An amount goes out in the currency the group
  has when it arrives, so no write is folded into another across a queued change of currency.
  Amounts in the new currency wait if the change itself is waiting. An amount made before the
  change that is still here once it lands, because it needs the member, follows the group to
  the new currency, as the rows on the server do (ADR 0007).
- **A leave goes last.** Nobody can send a member's writes once they are out. Anything done in
  the group goes ahead of the leave, and the leave waits while one of those writes needs the
  member. The group is hidden meanwhile, but its copy is kept, and **Unsent changes** on the
  groups list shows what is waiting. A removal waits for the group's earlier writes in the
  same way. The copy is deleted when the server confirms the leave.
- **An outstanding balance refuses a leave or a removal.** The group or the member comes back
  with a notice saying why, and the member can try again or drop the change. Trying again puts
  it behind whatever was done since, such as the payment that settles the balance.
  `balances_pending` is not a refusal: it is sent again later.
- **An answer can mean it already landed.** `403` to a leave says the member is out already,
  and `404` to a removal says the same of the other member. Both count as done. `403` to a
  removal says the member removing has lost access, which is a real refusal.
- **A new photo is a file beside the store** until the server has it. The upload URL expires,
  so it is asked for at each send. The name and the photo are one write, sent whole each time.

**One failing write does not hold up the others.** What a failed send means decides who waits:

- No answer at all means the network is down, so the whole queue pauses. A write the server
  answers with a 5xx waits on its own timer, with the rest of its group behind it, while the
  other groups go on. A second write failing in a row means an outage, and the queue pauses as a
  whole, so an outage gets one request per pause and not one per write.
- The delays are 2, 5, 15, 30, 60 and then 300 seconds. They start over when any write gets an
  answer, the network comes back, the app returns to the foreground or the member pulls to
  refresh.
- A form waits up to 8 seconds for its write. When the write cannot go out before a retry, the
  form closes at once and the row shows as waiting.

**A row the server lists is an answer too.** When the answer to a create or a payment is lost
and the group is read before the resend, the row comes back under the same `clientId`. The
client takes it as the answer: it shows once, counts once, and is not sent again.

**Save as new keeps what the member last saw.** A create, a payment or an edit whose row someone
deleted waits in **Unsent changes**, which says what happened: a new row was saved and then
deleted, or the row was deleted before the edit arrived. **Save as new** makes one new write under
a new `clientId`, because the server refuses the old one for good. A create or a payment keeps its
place in the queue, and an edit becomes a create at the end of it. The rules:

- **The changes queued behind it go into the new row**, so it has the amounts and the text on the
  screen. An "only this" edit of a repeating expense stays queued behind the new one, for the same
  reason it is never folded into a create. So does everything after a queued change of currency.
- **A create that repeats still repeats**, from the date it had. If that is more than 30 days ago
  the server refuses it like any late create, and **Start today** moves it.
- **An edit of "this and following" repeats too, but only when the recurring expense is gone.**
  While the group's saved rows still show it repeating, the new row is a plain expense, or the
  group would pay twice each time.
- **A delete queued behind the write settles it.** The row is gone on both sides, so both writes
  are dropped and the member is not asked. Deleting only the first expense of a new repeating
  create still asks, because the repeats were to stay.

One case is not covered. When someone deletes only the first expense of a new repeating create, its
repeats go on, and nothing on the rows says which create they came from. Saving it as new then
starts a second recurring expense, which the member sees in Plans.

**A confirmed write stays on the device until a read returns it.** The saved rows, summary,
group and list are updated when the write is confirmed, so an app killed before the next read
opens on what was sent. The server works its balances out after it answers, so a read right
behind a write may return the figure from before it. The group and the groups list hold their
own figure until the server's moves. The list also counts the unsent writes of groups not opened
since launch, from their saved rows.

**Only a rejected session signs out.** A `401` that a refresh does not cure does; any other
answer to the profile read keeps the member in. The queue stays on the device under that
member's id. It goes out when the same person signs in again, and a request made for one person
is dropped rather than sent with another's token.

**What needs a connection says so.** Signing in, creating an invite, looking up or accepting
one, and deactivating or deleting the account are never queued. Each needs an answer from the
server before the member can go on, or ends the session the queue belongs to. Without a
network they change nothing and say that they need one.

**A group can be made offline.** It is in the list and open at once, under a negative id from a
counter kept in the store. Groups and rows share the counter, so no id repeats after a relaunch
or stands for both. The rules:

- **The group's create goes first, and the rest of its writes wait for it.** When the server
  answers, one SQLite transaction removes the create, points every other write of the group at
  the real id, updates the saved groups list and keeps the pair of ids. If the app is killed
  before that transaction, the create is still queued, and sending it again finds the same group
  by its `clientId`. The pair of ids stays, so a screen or a sheet opened under the local id goes
  on working: its session takes the real id in place, and what it saves is pointed there.
- **Only the server can make a group a real one.** A group under a local id is never read from
  the server. Its rows, Plans, Charts and balances are all this device's.
- **An edit of the group is folded into its create** while the create certainly has not landed.
  A new currency relabels the amounts waiting with it, which are all this member's. Once the
  create may have landed, the edit is queued behind it, with the currency in its place.
- **Leaving a group that was never sent drops it** and everything queued for it, after an alert
  that says so. If the create may have landed, the leave is queued behind it instead.
- **A refused create holds the group's writes.** The group stays usable, and **Unsent changes**
  offers to try again or to discard the group with everything in it, which asks first.
- **An invite needs the real id.** With a connection, the invite screen sends the group and
  waits for it. Without one it says that it needs a connection.

**An expense that repeats can be made offline too.** Plans lists it at once. A change to it
before it is sent is folded into the create when it means the same thing there: any plain edit
of its first row with "this and following", and a delete of it all. "Only this" is queued behind
the create, because it splits the first expense from the ones that follow. Repeats that come due
while the create waits do not show until it is sent, as with a "this and following" edit: the
server adds them when the create arrives. The server refuses one that starts more than 30 days
ago. The write then waits in **Unsent changes**, where **Start today** moves its start and
keeps the number of installments.

## Consequences

- Rows written before this have no `ClientId` and start at version 1.
- A row deleted before `DeletedClientId` existed has no record, so a create of it sent again
  still brings it back. So does one deleted by an older API host during a deploy.
- `DeletedClientId` is never cleaned up. A phone can stay offline for months, and the rows are
  small and few: only rows made with a `ClientId`, once deleted.
- It is not a change feed. It holds no row id and no time, and nothing reads it but a create. A
  client brings itself up to date by reading the whole group, as it did before. Delta sync is a
  later decision.
- The settlement cap is read from rows, not stored balances, because a client back online
  sends its expenses and then its settlement into a group that is still pending. See
  `0009-the-settlement-cap-reads-the-rows.md`.
- An edit that sends no `baseVersion` still applies to whatever is there, so older clients
  keep working unchanged.
