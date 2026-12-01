-- One-time setup of the EHRbase database on an existing PostgreSQL (16 recommended, same as the local image).
-- Same as /docker-entrypoint-initdb.d/createdb.sql in ehrbase/ehrbase-v2-postgres, but with psql variables.
-- Run as a superuser (CREATE ROLE / DATABASE / COLLATION / EXTENSION, ALTER FUNCTION need it):
--
--   psql -h <host> -U postgres \
--        -v db_user=ehrbase_restricted -v db_pass='...' \
--        -v db_user_admin=ehrbase -v db_pass_admin='...' \
--        -f k8s/db/ehrbase-db-setup.sql
--
-- EHRbase creates its tables itself (Flyway) on first start, using the admin user.

\set ON_ERROR_STOP on

CREATE ROLE :db_user WITH LOGIN PASSWORD :'db_pass';
CREATE ROLE :db_user_admin WITH LOGIN PASSWORD :'db_pass_admin';
CREATE DATABASE ehrbase ENCODING 'UTF-8' LOCALE 'C' TEMPLATE template0;
GRANT ALL PRIVILEGES ON DATABASE ehrbase TO :db_user_admin;
GRANT ALL PRIVILEGES ON DATABASE ehrbase TO :db_user;

\c ehrbase
-- libc locales depend on the OS, so ensure there always is an "en_US" collation using ICU
CREATE COLLATION IF NOT EXISTS "en_US" (provider = icu, locale = 'en-US');
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
CREATE SCHEMA IF NOT EXISTS ehr AUTHORIZATION :db_user_admin;
GRANT USAGE ON SCHEMA ehr TO :db_user;
ALTER DEFAULT PRIVILEGES FOR USER :db_user_admin IN SCHEMA ehr GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO :db_user;
ALTER DEFAULT PRIVILEGES FOR USER :db_user_admin IN SCHEMA ehr GRANT SELECT ON SEQUENCES TO :db_user;

CREATE SCHEMA IF NOT EXISTS ext AUTHORIZATION :db_user_admin;
GRANT USAGE ON SCHEMA ext TO :db_user;

CREATE EXTENSION IF NOT EXISTS "uuid-ossp" SCHEMA ext;

-- search_path so the extensions can be found
ALTER DATABASE ehrbase SET search_path TO ext;
-- ensure INTERVAL is ISO8601 encoded
ALTER DATABASE ehrbase SET intervalstyle = 'iso_8601';

ALTER FUNCTION jsonb_path_query(jsonb, jsonpath, jsonb, boolean) ROWS 1;
