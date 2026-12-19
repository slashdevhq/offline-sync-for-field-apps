# What the phone and the server say to each other

This is the exact JSON [`http_office.dart`](../sync_core/lib/src/http_office.dart) sends and accepts. Copy it, or write your own version of [`office.dart`](../sync_core/lib/src/office.dart) and choose your own format. A test compares the examples below with what the code really sends and answers.

## Rules for every answer

- **Repeat the change's `id`.** Without it, the phone doesn't believe the answer and tries again later. The same ID is in the request header `x-change-id`, so you can answer even if you can't read the rest.
- **`result` says what happened.** The phone reads that, not the HTTP code, with the exceptions below.
- **The phone never follows a redirect,** so the login can't end up at another address.

| HTTP code | What the phone does |
|---|---|
| **401**, with or without JSON | Keeps all work and asks for a login |
| **429**, or **503 with `Retry-After`** | Pauses everything for that long, at most an hour. `Retry-After` can be seconds or a date. A date needs a `Date` header too |
| **413**, **403**, **500** or anything else without our JSON | Tries that change again later. It's never taken as a final "no" |

## The phone sends a note or a status: `POST /changes`

With the header `authorization: Bearer <token>`.

```json
{"id": "5f1c...", "number": 12, "job": "DEMO-1", "person": "dana", "kind": "note", "phoneTime": "2026-12-19T09:00:00.000", "text": "Replaced the valve"}
```

```json
{"id": "81ab...", "number": 13, "job": "DEMO-1", "person": "dana", "kind": "status", "phoneTime": "2026-12-19T09:05:00.000", "status": "done", "base": 1}
```

- `number` is the order on that phone. `base` is the version of the status the person was looking at.
- **Compare `person` with the login.** `person` is who did the work, and the token is who is sending it. If they differ, refuse it. Never save it under the login's name, and never trust `person` alone.
- `phoneTime` can be wrong. Store it, and use your own clock for anything that matters.

## The server answers

Saved, or already saved earlier. For a status, add the new version. Give a repeated ID the same answer as the first time.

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

Never. Trying again won't help. The person reads `why`, so write it for them.

```json
{"result": "refused", "id": "5f1c...", "why": "You are not on this job"}
```

## Photos: `POST /photos`, then the parts

```json
{"id": "c07e...", "number": 14, "job": "DEMO-1", "person": "dana", "kind": "photo", "phoneTime": "2026-12-19T09:06:00.000", "length": 200000, "crc": 305419896}
```

The server says how many bytes it has. For a new photo that's 0.

```json
{"result": "partway", "id": "c07e...", "received": 65536}
```

The phone then sends the next bytes, as they are, to `POST /photos/<id>?from=65536`. Answer `partway` after each part and `saved` after the last one. If a part doesn't start where you stopped, ignore it and say again how much you have.

`crc` is a CRC-32 of the whole photo. If it doesn't match at the end, throw the bytes away and answer 503. The phone starts again from 0.

## The list of jobs: `GET /jobs`

```json
{"result": "jobs", "jobs": [{"id": "DEMO-1", "title": "Replace water heater", "place": "12 Sample Street", "status": "assigned", "version": 1, "by": "office"}]}
```

Send only the jobs this person may see. `version` goes up by one each time the status changes.
