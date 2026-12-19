#!/bin/sh
set -eu
psql --username postgres --dbname postgres -v ON_ERROR_STOP=1 <<'SQL'
\getenv relay_password RELAY_DB_PASSWORD
CREATE ROLE muxrelay LOGIN PASSWORD :'relay_password' NOSUPERUSER NOCREATEDB NOCREATEROLE;
CREATE DATABASE muxrelay OWNER muxrelay;
SQL
