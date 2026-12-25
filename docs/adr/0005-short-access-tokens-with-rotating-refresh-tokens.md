# Short access tokens with rotating refresh tokens

Sign-in returns two credentials. The **access token** is the Splitty JWT, unchanged in
claims and signing, but valid for `Jwt:AccessTokenMinutes` (15) instead of 30 days. The
**refresh token** is 32 random bytes, base64url-encoded, opaque, and stored only as a
SHA-256 hash in the `RefreshToken` table. `POST /auth/refresh` trades it for a new access
token and a new refresh token; `POST /auth/logout` revokes it.

Each refresh revokes the presented row and inserts its replacement with
`ExpiresAt = now + Jwt:RefreshTokenDays` (90). The window slides, so a user who opens the
app at least once every 90 days never signs in again, and an abandoned device's credential
dies on its own. Every row belongs to a **family**, one sign-in on one device. Two devices
are two families, so signing out on one leaves the other alone.

JWT validation's clock skew drops from the 5-minute default to 30 seconds. At 5 minutes a
15-minute token would really last 20.

## Rejected: one longer JWT

Raising the old `Jwt:ExpiryDays` (30) only moves the date when users are thrown out. It
also lengthens the worst case for a leaked token. A JWT cannot be revoked, so signing out
on a device would leave its token working until it expired.

## Rejected: reissuing the JWT on a sliding basis

The server could hand back a fresh JWT on every request, or on a `/refresh` that accepts
the current one, with no server-side state. That keeps users signed in, but a stolen token
can then be renewed forever, and nothing can revoke it, logout included. Revocation needs a
row the server can mark. Once that row exists, the long-lived credential should be the one
behind it, and the stateless JWT should be short.

## Reuse detection

A refresh token is used once. If one that is finished comes back, either the client or someone
holding a copy is replaying it, and the server cannot tell which. It revokes every live row in
the family and returns 401. Whoever was holding the newest token, the user or an attacker, has
to sign in again. That lockout is the point: a stolen refresh token stops working as soon as
both parties have used it. A token is finished when its replacement was used or revoked, or when
it was used more than 30 days ago. Until then it can still recover a lost answer.

## Recovering a lost answer

A rotation can commit and its answer never reach the phone. The app then still holds the old
token and sends it again. Treating that as reuse signed the member out, usually just as the
network came back, and signing in again needs a network. So a used token gets a new pair when all
of these hold:

- rotation revoked it (`ReplacedById` is set), and at most 30 days ago;
- its replacement is live, so nobody used it;
- the token has not expired and the account is open.

Only the replacement's hash is stored, so it cannot be sent again. One transaction revokes it,
inserts another and points the presented row at the new one. `RevokedAt` on the presented row
does not move, so asking again does not extend the 30 days, however many answers are lost. The
dropped replacement keeps `ReplacedById` null, so presenting it is reuse. Each recovery is logged
with the user and the family, never the token or its hash.

**What this weakens.** Before, a used token was worthless to whoever stole it. Now the last one
used works until the phone refreshes again. The thief gets a session, and keeps it while the
phone stays idle. The phone's next refresh presents the dropped replacement and ends the session
for both, though the thief's last access token lives out its 15 minutes. If the phone never comes
back, nothing ends it, as with a stolen newest token before this. Older tokens in the chain are
still worthless and still end the family.

**Why 30 days.** Without a limit, the token's own expiry would allow up to 90. The limit protects
idle phones from a copy found late, such as in an old log. A phone can lose the answer and then
stay offline for a whole trip, so seconds or hours would not fix the bug. The cost is that a phone
offline for longer than 30 days after losing an answer has to sign in again. Its unsent writes are
kept (ADR 0008).

**Rejected: returning the same replacement again.** Deriving it from the presented token would
make a resend harmless. But a thief could then follow the phone one step behind and always be
given the token the phone holds, and nothing would ever look like reuse.

## Two requests at once

Every write to a family first locks its user's row, then changes only a row that is still live. Of
two requests that read the same rows, one changes them. The other writes nothing and answers 503,
whether both rotate, both recover, or one recovers while the other uses the replacement. No order
leaves two live tokens in a family.

The loser does not recover on the spot, because it may be a request the app gave up on. Recovering
would revoke the token the app has just been given. It is a 503 because the app signs out on a 401
and may give up an offline write on another 4xx. Sent again, the token is judged by the rows as
they are then.

The lock is also what makes signing out and closing an account final. Without it they missed a
replacement that was inserted but not committed, which stayed live and could now be recovered.

One order still signs the member out, as it did before. If a request the app gave up on is held up
before the API reads its token, and the app's second try is answered first, the late one looks like
a lost answer and drops the token the app holds.

## The 401 is generic

Unknown, expired, revoked and reused tokens all get the same 401 and message, and logout
answers 204 for any token. A different answer would tell an attacker which tokens once
existed. Logout with no token at all is also 204, because signing out should never show
the user an error.

## Account closure

ADR 0004 revokes access tokens with a per-request user lookup and a `TokenVersion` bump on
deactivation. Refresh tokens are covered as well. Deactivating revokes every family the user
holds, so a lost phone's refresh token cannot mint a token with the new version once the
user signs in again. Deleting the account deletes the user's `RefreshToken` rows. The cascade
cannot do this, because the user row survives as a tombstone. Refresh also refuses a
deactivated or deleted user outright. Nothing can be recovered afterwards, reactivated or not,
because the replacement is no longer live.

## Not covered

There is no absolute lifetime for a family beyond the sliding window, no purge of expired
or revoked rows, no list of active sign-ins, and no rate limit on `/auth/refresh`. Tokens
issued before this change were not upgraded, because the app had no real users yet.
