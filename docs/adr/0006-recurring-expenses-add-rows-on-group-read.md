# Recurring expenses add rows on group read

A recurring expense is a rule row. Each repeat becomes an ordinary `Expense` row, added only
once it is due and only when `GET group` (or a leave, a member removal, or the create of a
repeating expense) notices that it is due.
There is no timer and no virtual repeat. Replay, stats, the settlement cap, and the expense list
therefore read real rows and stay unchanged. Repeats are normal expenses that can be edited or
deleted one at a time. One row per repeat matches what manual entry would write; the waste
avoided is rows created ahead of time.

Of the reads, `GET group` alone catches up, because opening a group sends the group, expense, and
summary reads in parallel. If all three did, they would race to add the same repeats.

The create of a repeating expense catches up too. One made offline can arrive up to 30 days after
its start (ADR 0008), with repeats already due, and the app then reads the expenses and the
summary without opening the group. The expense is saved before the catch-up runs, so if the
catch-up fails the next `GET group` adds them.

A save that changes a recurring expense goes through only if its `AddedThrough` and `UpdatedAt`
are still the ones that were read. Both are needed: catch-up moves `AddedThrough`, and an edit
can put it back on the day it was but always moves `UpdatedAt`. So when two writes cross, one of
them saves nothing:

- A catch-up reads again and adds what is still due, often nothing. Two members opening the
  group at once add each repeat once, and opening it while someone deletes the recurring expense
  still answers.
- A "this and following" edit or stop is refused with `409 version_conflict`, like any edit that
  loses a race (ADR 0008). Sending it again works.
- A "this and following" delete is done again, so an expense added meanwhile is not left behind.

They read the recurring expense before its expenses, so one added in between is noticed.

A "this and following" edit or stop also catches the group up, because the new days may already
be due. It does so after its own save has committed. A catch-up saves every recurring expense of
the group with something due, always in the same order, while the edit has already saved one of
them. In one transaction, an edit of the second and a catch-up elsewhere that had saved the first
waited for each other, and Postgres ended one of them. If the catch-up fails, the edit stands and
the next `GET group` adds what is due.

## Considered Options

- **Timer (Splitwise).** A scheduled job adds repeats as they come due. Rejected: no scheduler
  exists, and the app does not need one.
- **Virtual repeats.** Store only the rule, and expand repeats in every money reader. Rejected:
  each reader needs expansion code, stored balances go stale without a write, rule edits need
  revisions to remember past amounts, and editing one repeat needs a skip table.

## Consequences

A group nobody opens adds nothing. When it is next opened, every repeat due since then is added,
with no limit. On that first open, the parallel expense and summary reads may miss the new
expenses until the next refresh.

Catch-up copies the split template without the membership checks an expense write runs. So
every recurring expense a user pays for or shares in is deleted when that user leaves, is
removed, or deletes their account (ADR 0004), and nothing is ever billed to someone outside
the group or to a tombstone.

A "this and following" edit rewrites the later expenses that are still there instead of
deleting and adding them again. Each keeps its place, so the nth repeat after the edited
expense stays the nth, and one deleted on its own stays deleted. A place whose new day is not
due yet is dropped, because nothing is added before it is due.

The edited expense's day becomes the new start, with one exception. A monthly expense from the
31st falls on 30 September, and a yearly one from 29 February on 28 February. That is the month's
doing, not the member's, so an edit from there that changes neither the date nor the frequency
leaves the start where it was, and October goes back to the 31st. A date the member picks always
becomes the start, and a new frequency counts from the day the edited expense is on.

An added expense is stored as local midnight in the zone the recurring expense had then, which
can be another day in the zone it has now. An edit from such an expense uses the day it came due
on. Its zone is not stored, but the hour of the instant tells the day. Only zones on either side
of the date line share an hour, and there `LocalCalendar.DayStartingAt` picks one.

A recurring expense with an end adds no day after it, and a following edit drops a place
after the end the same way. When it has added its last due day it is finished, not deleted:
its installments are numbered by counting the rows linked to it, so the row must stay.
