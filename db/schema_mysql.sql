-- =====================================================================
-- Campus Resource Reservation and Check-in System
-- SWE307 Term Project - Database schema (MySQL 8.0.16 or later)
-- Version: 0.2 (MySQL version of the first draft)
--
-- Requires MySQL 8.0.16+ so that CHECK constraints are enforced.
-- All DATETIME values are stored in UTC (MySQL DATETIME has no time zone).
-- Values marked ASSUMPTION are pending group decisions; they live in the
-- "settings" table and can be changed without altering the schema.
-- =====================================================================

CREATE DATABASE IF NOT EXISTS campus_reservation
    CHARACTER SET utf8mb4
    COLLATE utf8mb4_0900_ai_ci;   -- case-insensitive, so e-mails compare case-insensitively
USE campus_reservation;

-- ---------------------------------------------------------------------
-- Users (FR-01, NFR-01)
-- ---------------------------------------------------------------------
CREATE TABLE users (
    id             BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    student_id     VARCHAR(20)  NULL,                       -- NULL for staff/admin accounts
    full_name      VARCHAR(120) NOT NULL,
    email          VARCHAR(190) NOT NULL,
    password_hash  VARCHAR(255) NOT NULL,                   -- bcrypt / argon2, never plain text
    role           ENUM('student', 'admin') NOT NULL DEFAULT 'student',
    no_show_count  INT UNSIGNED NOT NULL DEFAULT 0,
    blocked_until  DATETIME     NULL,                       -- booking block after repeated no-shows
    is_active      BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at     DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    UNIQUE KEY uq_users_email (email),
    UNIQUE KEY uq_users_student_id (student_id)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- Resources: rooms, labs, equipment (FR-02, FR-09)
-- total_quantity is 1 for rooms and labs, >= 1 for equipment
-- ---------------------------------------------------------------------
CREATE TABLE resources (
    id              BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    name            VARCHAR(120) NOT NULL,
    type            ENUM('room', 'lab', 'equipment') NOT NULL,
    description     TEXT         NULL,
    location        VARCHAR(160) NULL,
    capacity        INT UNSIGNED NULL,
    total_quantity  INT UNSIGNED NOT NULL DEFAULT 1,
    status          ENUM('active', 'inactive', 'maintenance') NOT NULL DEFAULT 'active',
    created_at      DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    CONSTRAINT chk_resource_capacity CHECK (capacity IS NULL OR capacity > 0),
    CONSTRAINT chk_resource_quantity CHECK (total_quantity >= 1),
    CONSTRAINT chk_quantity_only_for_equipment
        CHECK (type = 'equipment' OR total_quantity = 1),
    KEY idx_resources_type_status (type, status)
) ENGINE=InnoDB;

-- Weekly operating hours per resource (FR-03)
CREATE TABLE operating_hours (
    id           BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    resource_id  BIGINT UNSIGNED NOT NULL,
    weekday      TINYINT UNSIGNED NOT NULL,                 -- 0 = Monday ... 6 = Sunday
    open_time    TIME NOT NULL,
    close_time   TIME NOT NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_hours_resource_day (resource_id, weekday),
    CONSTRAINT fk_hours_resource FOREIGN KEY (resource_id)
        REFERENCES resources (id) ON DELETE CASCADE,
    CONSTRAINT chk_weekday CHECK (weekday BETWEEN 0 AND 6),
    CONSTRAINT chk_valid_hours CHECK (open_time < close_time)
) ENGINE=InnoDB;

-- Unavailable periods: maintenance, holidays, exams (FR-09)
CREATE TABLE blackout_periods (
    id           BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    resource_id  BIGINT UNSIGNED NOT NULL,
    start_time   DATETIME NOT NULL,
    end_time     DATETIME NOT NULL,
    reason       VARCHAR(200) NULL,
    created_by   BIGINT UNSIGNED NULL,
    PRIMARY KEY (id),
    KEY idx_blackout_resource (resource_id, start_time),
    CONSTRAINT fk_blackout_resource FOREIGN KEY (resource_id)
        REFERENCES resources (id) ON DELETE CASCADE,
    CONSTRAINT fk_blackout_user FOREIGN KEY (created_by)
        REFERENCES users (id),
    CONSTRAINT chk_valid_blackout CHECK (start_time < end_time)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- Reservations (FR-04, FR-05, BR-02, BR-03, BR-04)
--
-- MySQL has no exclusion constraint, so double booking is prevented in the
-- service layer with a transaction that locks the resource row first.
-- The same pattern covers rooms/labs (total_quantity = 1) and equipment
-- (total_quantity > 1). See the booking procedure below.
-- ---------------------------------------------------------------------
CREATE TABLE reservations (
    id            BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    user_id       BIGINT UNSIGNED NOT NULL,
    resource_id   BIGINT UNSIGNED NOT NULL,
    start_time    DATETIME NOT NULL,
    end_time      DATETIME NOT NULL,
    quantity      INT UNSIGNED NOT NULL DEFAULT 1,
    status        ENUM('confirmed', 'checked_in', 'completed', 'cancelled', 'no_show')
                  NOT NULL DEFAULT 'confirmed',
    created_at    DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    cancelled_at  DATETIME NULL,
    PRIMARY KEY (id),
    KEY idx_res_user (user_id, start_time),
    KEY idx_res_resource_time (resource_id, start_time, end_time),
    KEY idx_res_status_time (status, start_time),           -- used by the no-show job
    CONSTRAINT fk_res_user FOREIGN KEY (user_id) REFERENCES users (id),
    CONSTRAINT fk_res_resource FOREIGN KEY (resource_id) REFERENCES resources (id),
    CONSTRAINT chk_valid_period CHECK (start_time < end_time),
    CONSTRAINT chk_res_quantity CHECK (quantity >= 1)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- QR tokens (FR-06, BR-05): unique and single-use
-- Only a hash of the signed token is stored.
-- ---------------------------------------------------------------------
CREATE TABLE qr_tokens (
    id              BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    reservation_id  BIGINT UNSIGNED NOT NULL,
    token_hash      CHAR(64) NOT NULL,                      -- SHA-256 hex of the token
    expires_at      DATETIME NOT NULL,
    used_at         DATETIME NULL,
    PRIMARY KEY (id),
    UNIQUE KEY uq_qr_reservation (reservation_id),
    UNIQUE KEY uq_qr_token_hash (token_hash),
    CONSTRAINT fk_qr_reservation FOREIGN KEY (reservation_id)
        REFERENCES reservations (id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- Check-in attempts (FR-07): every scan is logged, including failures
-- ---------------------------------------------------------------------
CREATE TABLE check_ins (
    id              BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    reservation_id  BIGINT UNSIGNED NULL,                   -- NULL if the token is not recognised
    scanned_by      BIGINT UNSIGNED NULL,
    scanned_at      DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    result          ENUM('success', 'invalid', 'duplicate', 'late', 'early', 'not_authorized')
                    NOT NULL,
    PRIMARY KEY (id),
    KEY idx_checkins_reservation (reservation_id),
    CONSTRAINT fk_checkin_reservation FOREIGN KEY (reservation_id) REFERENCES reservations (id),
    CONSTRAINT fk_checkin_user FOREIGN KEY (scanned_by) REFERENCES users (id)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- Audit log for administrator actions (FR-09, accountability)
-- ---------------------------------------------------------------------
CREATE TABLE audit_logs (
    id          BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    actor_id    BIGINT UNSIGNED NULL,
    action      VARCHAR(80) NOT NULL,
    entity      VARCHAR(60) NOT NULL,
    entity_id   BIGINT UNSIGNED NULL,
    created_at  DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    CONSTRAINT fk_audit_user FOREIGN KEY (actor_id) REFERENCES users (id)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- Settings: pending business decisions live here, not in code
-- ---------------------------------------------------------------------
CREATE TABLE settings (
    `key`        VARCHAR(80) NOT NULL,
    `value`      VARCHAR(80) NOT NULL,
    description  TEXT NULL,
    updated_at   DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`key`)
) ENGINE=InnoDB;

INSERT INTO settings (`key`, `value`, description) VALUES
    ('grace_period_minutes',          '15',  'ASSUMPTION: minutes after start before a booking becomes a no-show (BR-06)'),
    ('max_booking_minutes',           '120', 'ASSUMPTION: maximum length of one reservation'),
    ('advance_booking_days',          '14',  'ASSUMPTION: how far ahead a student may book'),
    ('qr_valid_before_start_minutes', '15',  'ASSUMPTION: QR becomes valid this long before the start time'),
    ('no_show_threshold',             '3',   'ASSUMPTION: no-shows before a temporary booking block'),
    ('no_show_block_days',            '7',   'ASSUMPTION: length of the booking block'),
    ('cancel_deadline_minutes',       '0',   'ASSUMPTION: 0 = cancel any time before start (BR-04)');

-- =====================================================================
-- BOOKING PROCEDURE (double-booking prevention, BR-03 and NFR-04)
-- Run these steps in the service layer inside ONE transaction.
-- Two intervals overlap when: existing.start < new.end AND existing.end > new.start
-- (half-open intervals, so a booking ending at 10:00 does not clash with one starting at 10:00)
--
--   START TRANSACTION;
--
--   -- 1. Lock the resource row so concurrent bookings for it run one at a time
--   SELECT id, type, total_quantity, status
--     FROM resources WHERE id = :resource_id FOR UPDATE;
--
--   -- 2. Count what is already booked in the requested period
--   SELECT COALESCE(SUM(quantity), 0) AS booked
--     FROM reservations
--    WHERE resource_id = :resource_id
--      AND status IN ('confirmed', 'checked_in')
--      AND start_time < :new_end
--      AND end_time   > :new_start;
--
--   -- 3. Application check: booked + :quantity <= total_quantity, otherwise
--   --    ROLLBACK and return HTTP 409 (conflict).
--
--   -- 4. Insert the reservation
--   INSERT INTO reservations (user_id, resource_id, start_time, end_time, quantity)
--   VALUES (:user_id, :resource_id, :new_start, :new_end, :quantity);
--
--   COMMIT;
--
-- Rooms and labs have total_quantity = 1, so any overlap blocks the booking.
-- Equipment allows overlaps until the total quantity is used up.
-- =====================================================================
