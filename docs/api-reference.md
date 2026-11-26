# Campus Resource Reservation – API Reference (v0.2)

Draft for the SWE307 group. Database: MySQL 8 (see `schema_mysql.sql`).
Values marked *assumption* are pending business decisions and can be changed in the `settings` table without changing the API.
Requirement IDs (FR-01 to FR-09) come from the initial business analysis and will be updated to match the final SRS.

## 1. Conventions

- **Base path:** `/api/v1`, JSON requests and responses.
- **Authentication:** `POST /auth/login` returns a token; send it as `Authorization: Bearer <token>`. Passwords are hashed (bcrypt or argon2).
- **Roles:** `student` and `admin`. Admin endpoints live under `/admin` and return `403` for students.
- **Times:** ISO 8601 with time zone, e.g. `2026-12-01T10:00:00+03:00`. Stored in UTC.
- **Error format:** `{ "error": "CODE", "message": "human readable text" }`.

| Status | Meaning |
|---|---|
| 200 / 201 | Success / created |
| 400 | Invalid input (e.g. end before start, past time) |
| 401 | Not logged in or token expired |
| 403 | Wrong role, or someone else's reservation |
| 404 | Resource or reservation not found |
| 409 | Conflict (overlapping reservation, not enough equipment quantity) |
| 422 | Business rule violated (outside operating hours, too long, too far ahead, user blocked) |

## 2. Authentication (FR-01)

| Method | Path | Description |
|---|---|---|
| POST | `/auth/login` | Body: `email`, `password`. Returns `token` and `user` (id, name, role). |
| POST | `/auth/logout` | Invalidates the current token. |
| GET | `/auth/me` | Returns the logged-in user. |

## 3. Resources and availability (FR-02, FR-03)

| Method | Path | Description |
|---|---|---|
| GET | `/resources` | Query: `type` (room, lab, equipment), `q` (search text), `capacity` (minimum). Lists active resources. |
| GET | `/resources/{id}` | Resource details, including location, capacity and total quantity. |
| GET | `/resources/{id}/availability?date=YYYY-MM-DD` | Free time slots for that day, based on operating hours, blackout periods and existing reservations. For equipment, includes the remaining quantity per slot. |

## 4. Reservations (FR-04, FR-05)

| Method | Path | Description |
|---|---|---|
| POST | `/reservations` | Body: `resource_id`, `start_time`, `end_time`, optional `quantity` (equipment only). Returns the reservation with status `confirmed`. |
| GET | `/reservations` | The logged-in student's reservations. Optional `status` filter. |
| GET | `/reservations/{id}` | One reservation (own only). |
| POST | `/reservations/{id}/cancel` | Cancels an own reservation before its start time (BR-04). Status becomes `cancelled`. |

**Creation checks (in order):** user is authenticated and not blocked; resource is active; period is in the future; inside operating hours; no blackout period; within the maximum length and advance-booking window *(assumptions: 120 minutes, 14 days)*; no overlap for rooms and labs, or enough remaining quantity for equipment.

The overlap check runs inside one database transaction that first locks the resource row (`SELECT ... FOR UPDATE`), so simultaneous requests cannot double-book (BR-03, NFR-04). See the booking procedure at the bottom of `schema_mysql.sql`.

## 5. QR code and check-in (FR-06, FR-07)

| Method | Path | Description |
|---|---|---|
| GET | `/reservations/{id}/qr` | Returns the QR payload (signed token) for an own, confirmed reservation. |
| POST | `/check-ins` | Body: `token`. Called by an administrator (or a scanning station). Validates the token and records attendance. |

**QR token:** signed (HMAC or JWT) and containing the reservation id and expiry. Only its hash is stored; it is single-use (BR-05). *Assumption:* valid from 15 minutes before the start until the end of the grace period.

**Check-in results** (always logged in `check_ins`):

| Result | Meaning | Reservation status |
|---|---|---|
| `success` | Valid token inside the allowed window | `checked_in` |
| `invalid` | Token unknown, tampered or expired | unchanged |
| `duplicate` | Token already used | unchanged |
| `early` | Before the allowed window | unchanged |
| `late` | After the grace period (already a no-show) | `no_show` |
| `not_authorized` | Caller is not an administrator | unchanged |

## 6. Automatic no-show handling (FR-08)

Not an endpoint. A scheduled job runs every minute and:

1. Finds `confirmed` reservations whose start time plus the grace period *(assumption: 15 minutes)* has passed without a successful check-in.
2. Sets their status to `no_show` and releases the remaining time.
3. Increments the student's `no_show_count`. After the threshold *(assumption: 3)*, sets `blocked_until` *(assumption: 7 days)*.

A second job marks `checked_in` reservations as `completed` after their end time.

## 7. Administrator endpoints (FR-09)

| Method | Path | Description |
|---|---|---|
| POST | `/admin/resources` | Create a resource. |
| PUT | `/admin/resources/{id}` | Edit a resource. |
| PATCH | `/admin/resources/{id}/status` | Set `active`, `inactive` or `maintenance`. |
| PUT | `/admin/resources/{id}/hours` | Set weekly operating hours. |
| POST | `/admin/resources/{id}/blackouts` | Add an unavailable period (reason, start, end). |
| GET | `/admin/reservations` | All reservations. Filters: `resource_id`, `user_id`, `status`, `from`, `to`. |
| POST | `/admin/reservations/{id}/cancel` | Cancel any reservation (e.g. when a resource becomes unavailable). |
| GET | `/admin/dashboard/stats` | Counts of reservations, attendance, no-shows and utilization per resource. |
| GET | `/admin/settings` | Read the business-rule settings. |
| PUT | `/admin/settings` | Update settings (grace period, limits, thresholds). |

Every admin action is written to `audit_logs`.

## 8. Reservation status transitions

| From | To | Trigger |
|---|---|---|
| (new) | `confirmed` | Successful booking |
| `confirmed` | `checked_in` | Successful QR check-in |
| `confirmed` | `cancelled` | Cancelled by student or admin before start |
| `confirmed` | `no_show` | Grace period passed without check-in |
| `checked_in` | `completed` | End time passed |

## 9. Pending decisions for the group

- Equipment: booked by quantity (current draft) or by individual item?
- Grace period, maximum booking length, advance-booking window, cancellation deadline.
- No-show penalty: threshold and block length, or no penalty.
- QR validity window, and who scans (administrator only, or also a scanning station).
- Whether staff or lecturer roles are needed beyond student and admin.
- Measurable performance targets (response time, concurrent users).
