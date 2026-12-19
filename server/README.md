# What the phone and the server say to each other

Build a server from this page and the app in [`sync_core/`](../sync_core) can use it. It's the exact JSON that [`http_office.dart`](../sync_core/lib/src/http_office.dart) sends and accepts. Prefer another format? Write your own version of [`office.dart`](../sync_core/lib/src/office.dart), but keep [the rules](#rules-that-keep-work-safe).

The pretend server in this folder follows every rule except the database ones, because it keeps everything in memory. Tests compare the examples below with the real requests, and [`server_test.dart`](../tests/server_test.dart) checks the rules. Those are good cases to copy for your own server.

## Rules that keep work safe

### Change IDs

1. **Look up the ID before anything else.** If you've already saved that change, send the same answer as the first time. Do that even if the job has been closed, changed or given away since.
2. **Remember only `saved` answers.** Never remember a conflict, a refusal or "try later". After a conflict, the same ID may come back with a new `base`, because the person chose "use mine". After a refusal, it may come back with a new `text`, or unchanged. Each time is a fresh try: check it from the start. If you remember the first "no", the person can never get their work through.
3. **Check that a repeat really is the same change.** Compare the person, `job`, `kind`, `text`, `status`, `length` and `crc` with what you saved. If one differs, refuse it. **Leave `base` out,** and `number` and `phoneTime` too.
4. **Save the change, its ID and the answer in one database transaction,** with a rule in the database that an ID can exist only once. The phone stops waiting after 20 seconds and sends again, so two copies can arrive at the same moment. If the second one hits that rule, look up the first answer and send it.
5. **Keep IDs for longer than any phone can stay offline.** Forever is simplest.

### Who may do what

Check this after the ID, and before anything about the job.

1. **Compare `person` with the login.** `person` is who did the work, and the token is who is sending it. If they differ, refuse it. Never save it under the login's name, and never trust `person` alone.
2. **Check every new change:** may this person work on this job, and is the job still open? The app's own checks don't protect you.

### Status changes

1. **If the job already has the requested status, answer `saved` with the current version,** whatever the `base` is. Both people want the same thing. Don't raise the version.
2. **Otherwise compare `base` with the job's version.** If they're equal, change the status, raise the version by one and answer `saved` with the new version. If not, change nothing and answer `conflict`.
3. **Compare and change in one step,** for example `UPDATE ... WHERE id = ? AND version = ?`. If no row changed, someone was faster: start again at step 1.
4. **Raise the version for every status change,** also the ones made in the office or by another system. Otherwise the phone can't notice them.

## Rules for every answer

- **Repeat the change's `id`.** Without it, the phone doesn't believe the answer and tries again later. The same ID is in the request header `x-change-id`, so you can answer even if you can't read the rest.
- **`result` says what happened.** The phone reads that and not the HTTP code, with the exceptions below. The pretend server uses 200 for `saved`, `partway` and `jobs`, 409 for `conflict` and 422 for `refused`.
- **Use `refused` only when trying again can't help.** For a fault on your side, answer 500 or 503. The phone keeps the work and tries again.
- **The phone never follows a redirect,** so the login can't end up at another address.

| HTTP code | What the phone does |
|---|---|
| **401**, with or without JSON | Keeps all work and asks for a login |
| **429**, or **503 with `Retry-After`** | Pauses everything for that long, at most an hour. `Retry-After` can be seconds or a date. A date needs a `Date` header too |
| **413**, **403**, **500** or anything else without our JSON | Tries that change again later. It's never taken as a final "no" |

## Login and addresses

**The login page and its request are yours to build.** Afterwards the app calls `signIn(Session(name, token))`. `name` is what arrives as `person` in every change, so use a fixed user name or number, not a display name that can change.

Each request has the header `authorization: Bearer <token>`. The paths below start right after the host name: `https://example.com/changes`. Use https. The app refuses plain http, except to the same computer.

## The phone sends a note or a status: `POST /changes`

```json
{"id": "5f1c...", "number": 12, "job": "DEMO-1", "person": "dana", "kind": "note", "phoneTime": "2026-12-19T09:00:00.000", "text": "Replaced the valve"}
```

```json
{"id": "81ab...", "number": 13, "job": "DEMO-1", "person": "dana", "kind": "status", "phoneTime": "2026-12-19T09:05:00.000", "status": "done", "base": 1}
```

- `id` is 32 letters and digits. Treat it as text.
- `number` is the order on that phone. Changes can arrive in another order, and numbers can be missing. Two phones use the same numbers.
- `base` is the version of the status the person was looking at. `status` is any word your server knows.
- `phoneTime` can be wrong. Store it, and use your own clock for anything that matters.

## The server answers

Saved, now or earlier. For a status, add the version.

```json
{"result": "saved", "id": "5f1c..."}
```

```json
{"result": "saved", "id": "81ab...", "version": 2}
```

The status was changed by someone else. Send what you have now. The person decides.

```json
{"result": "conflict", "id": "81ab...", "status": "cancelled", "version": 2, "by": "sam"}
```

Trying the same thing again won't help. The person reads `why`, so write it for them.

```json
{"result": "refused", "id": "5f1c...", "why": "You are not on this job"}
```

## Photos: `POST /photos`, then the parts

```json
{"id": "c07e...", "number": 14, "job": "DEMO-1", "person": "dana", "kind": "photo", "phoneTime": "2026-12-19T09:06:00.000", "length": 200000, "crc": 305419896}
```

All the ID rules count here too. If the photo is too big or not allowed, refuse it now, before the upload. Otherwise say how many bytes you have. For a new photo that's 0.

```json
{"result": "partway", "id": "c07e...", "received": 65536}
```

The phone then sends the next bytes, as they are, to `POST /photos/<id>?from=65536`, at most 65,536 at a time.

- **After each part,** answer `partway` with the new total.
- **If a part doesn't start where you stopped,** ignore it and say again how much you have.
- **After the last part,** check `crc`, a CRC-32 of the whole photo. If it doesn't match, throw the bytes away and answer 503 without `Retry-After`. The phone starts again from 0.
- **Then check the job and the person once more,** because an upload can take hours. If it's fine, save it and answer `saved`. If not, delete the bytes and answer `refused`, so a later try starts from 0.
- **Never answer `partway` with the full length.** The phone has nothing left to send then, and the photo gets stuck. If `POST /photos` comes in and you already have every byte, for example after a crash, do the two checks above right away and answer `saved` or `refused`.
- **Ignore a part that runs past `length`.** If a part comes in for a photo you already saved, give its owner the first answer again.
- **If you don't know the upload,** answer 503 as well. The phone begins again with `POST /photos`. So you may delete half photos after a few days.
- **Keep half photos per person.** Nobody else may add to one or ask about it. If the same ID comes back with another `length` or `crc`, refuse it.

## The list of jobs: `GET /jobs`

```json
{"result": "jobs", "jobs": [{"id": "DEMO-1", "title": "Replace water heater", "place": "12 Sample Street", "status": "assigned", "version": 1, "by": "office"}]}
```

Send only the jobs this person may see, always the whole list. `by` is who changed the status last.

## Make trouble yourself

Start the pretend server with `dart server/mock_server.dart`, then switch trouble on from another window:

```bash
curl -d '{"dropReply": 2}' http://localhost:8090/trouble
curl -d '{"expireLogins": true}' http://localhost:8090/trouble
curl -d '{"someoneChanges": {"job": "DEMO-1", "status": "cancelled"}}' http://localhost:8090/trouble
```

There's also `slowMs`, `errors`, `busySeconds` and `wifiPage`. It only answers your own computer, has no passwords, and forgets everything when it stops.
