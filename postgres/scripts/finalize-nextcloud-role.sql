\set ON_ERROR_STOP on

BEGIN;

CREATE TEMPORARY TABLE victoria_nextcloud_role_input (
    app_user text NOT NULL
) ON COMMIT DROP;

INSERT INTO victoria_nextcloud_role_input (app_user)
VALUES (convert_from(decode(:'app_user_b64', 'base64'), 'UTF8'));
\unset app_user_b64

DO $victoria$
DECLARE
    requested_user text;
    requested_role record;
BEGIN
    SELECT app_user
    INTO STRICT requested_user
    FROM victoria_nextcloud_role_input;

    SELECT oid, rolcanlogin, rolsuper, rolcreatedb, rolcreaterole,
           rolreplication, rolbypassrls, rolconfig, rolvaliduntil
    INTO STRICT requested_role
    FROM pg_roles
    WHERE rolname = requested_user;

    IF requested_user = current_user
       OR requested_role.rolsuper
       OR requested_role.rolcreatedb
       OR requested_role.rolcreaterole
       OR requested_role.rolreplication
       OR requested_role.rolbypassrls
       OR requested_role.rolconfig IS NOT NULL
       OR requested_role.rolvaliduntil IS NOT NULL THEN
        RAISE EXCEPTION
            'Refusing to enable a privileged Nextcloud database role';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_auth_members
        WHERE member = requested_role.oid
           OR roleid = requested_role.oid
    ) THEN
        RAISE EXCEPTION
            'Nextcloud database role has unexpected memberships';
    END IF;

    EXECUTE format(
        'ALTER ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS',
        requested_user
    );
    EXECUTE format(
        'GRANT CONNECT ON DATABASE %I TO %I',
        current_database(),
        requested_user
    );
    EXECUTE format(
        'GRANT USAGE, CREATE ON SCHEMA public TO %I',
        requested_user
    );
END
$victoria$;

COMMIT;
