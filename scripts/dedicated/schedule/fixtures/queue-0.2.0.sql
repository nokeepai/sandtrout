BEGIN TRANSACTION;
CREATE TABLE events (
            id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, created INTEGER NOT NULL,
            run_id INTEGER, scope TEXT NOT NULL, text TEXT NOT NULL, state TEXT NOT NULL,
            detail TEXT NOT NULL DEFAULT '', request TEXT UNIQUE, payload TEXT
        );
CREATE TABLE jobs (
            name TEXT PRIMARY KEY, config TEXT NOT NULL, next_at INTEGER, queued_at INTEGER
        );
INSERT INTO "jobs" VALUES('hourly','{"name": "hourly", "cwd": "work/shop", "argv": ["/bin/sh", "-c", "echo ran >> hourly.txt"], "every_minutes": 60, "timeout_seconds": 60, "stdin": "in", "control_id": "6888cb4b0fa043d79d8478bc426f0579"}',4000000000,NULL);
INSERT INTO "jobs" VALUES('off','{"name": "off", "cwd": "work/shop", "argv": ["/bin/sh", "-c", "echo ran >> off.txt"], "every_minutes": 60, "timeout_seconds": 60, "stdin": "in", "control_id": "b10f540f41474dd8a988dd2efbb18fa6"}',NULL,NULL);
INSERT INTO "jobs" VALUES('by-hand','{"name": "by-hand", "cwd": "work/shop", "argv": ["/bin/sh", "-c", "echo ran >> by-hand.txt"], "every_minutes": 60, "timeout_seconds": 60, "stdin": "in", "control_id": "06b2b9afbe1a4d97ab55d7c56533ffa5"}',NULL,1798660397);
INSERT INTO "jobs" VALUES('cut-off','{"name": "cut-off", "cwd": "work/shop", "argv": ["/bin/sh", "-c", "echo ran >> cut-off.txt"], "every_minutes": 60, "timeout_seconds": 60, "stdin": "in", "control_id": "0dd7c196e9654dad8c4ea94c76e38661"}',NULL,NULL);
CREATE TABLE runs (
            id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL,
            started_at INTEGER NOT NULL, finished_at INTEGER, state TEXT NOT NULL,
            exit_code INTEGER, log TEXT NOT NULL DEFAULT ''
        );
INSERT INTO "runs" VALUES(1,'cut-off',1700000000,NULL,'running',NULL,'');
CREATE INDEX recent ON runs(name, id);
CREATE INDEX thread ON events(name,id);
CREATE INDEX delivery ON events(run_id,state);
CREATE INDEX phases ON events(run_id,id) WHERE scope='phase';
CREATE INDEX questions ON events(name,state,id) WHERE scope='question';
DELETE FROM "sqlite_sequence";
INSERT INTO "sqlite_sequence" VALUES('runs',1);
COMMIT;
PRAGMA user_version=1;
