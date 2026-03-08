# oracle-xe-batch-migrator

A Docker-based toolkit for batch migration from Oracle to PostgreSQL using Oracle XE as an intermediate staging layer.

Designed for large databases that exceed XE storage limits, but where individual tables fit within the constraints.

---

## Architecture

```mermaid
flowchart LR
    DUMP[Oracle .dmp]
    XE[Oracle XE]
    ORA2PG[Ora2Pg]
    PG[PostgreSQL]

    DUMP --> XE
    XE --> ORA2PG
    ORA2PG --> PG
```

---

## Features

- Dump inspection without full import (rows and sizes)
- Per-table migration to stay within Oracle XE limits
- Automated constraint, index, and trigger migration
- Clean project structure with dynamic configuration

---

## Usage

### 1. Configure environment

Copy and edit the `.env` file with your credentials:

```bash
cp .env.example .env
```

### 2. Start containers

```bash
docker compose up -d
```

### 3. Place dump file

Place your Oracle Data Pump export in the `dpdump/` directory:

```text
dpdump/backup.dmp
```

### 4. Step-by-Step Migration Workflow

Follow these steps in the exact order:

#### A. Discovery

List all schemas and tables in the dump, including row counts and sizes, to plan your batches.

```bash
sh tools/list_tables_from_dmp.sh
```

#### B. Data Migration

Migrate specific tables to PostgreSQL. Remember that **Oracle XE has a ~12GB storage limit**, so migrate only what fits at a time. The script automatically drops tables from XE after each migration to free up space.

```bash
sh tools/migrate_tables.sh SCHEMA.TABLE1 SCHEMA.TABLE2
```

#### C. Constraint & Trigger Migration

Once data for a schema is migrated, run this to restore relationships, indexes, and triggers.

```bash
sh tools/migrate_constraints.sh SCHEMA
```

#### D. Cleanup

When the migration is finished, shut down the environment and clean up temporary files.

```bash
sh tools/cleanup.sh
```

---

## Use Case

Ideal for:

- M&A carve-outs
- Audit recovery
- Legacy system extraction
- Environments where full Oracle license is not available

---

## Disclaimer

**Oracle XE has storage limits (~12GB).**
This tool assumes individual tables fit within that constraint. Larger tables should be handled individually or via partial exports.
