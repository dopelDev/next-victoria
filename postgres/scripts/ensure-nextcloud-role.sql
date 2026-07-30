\set ON_ERROR_STOP on

BEGIN;

CREATE TEMPORARY TABLE victoria_nextcloud_role_input (
    app_user text NOT NULL,
    lock_existing boolean NOT NULL
) ON COMMIT DROP;

INSERT INTO victoria_nextcloud_role_input (app_user, lock_existing)
VALUES (
    convert_from(decode(:'app_user_b64', 'base64'), 'UTF8'),
    :'lock_existing'::boolean
);
\unset app_user_b64
\unset lock_existing

DO $victoria$
DECLARE
    requested_user text;
    requested_lock boolean;
    requested_role record;
BEGIN
    SELECT app_user, lock_existing
    INTO STRICT requested_user, requested_lock
    FROM victoria_nextcloud_role_input;

    IF requested_user = '' OR octet_length(requested_user) > 63 THEN
        RAISE EXCEPTION
            'Nextcloud database role must contain between 1 and 63 bytes';
    END IF;

    IF requested_user = current_user THEN
        RAISE EXCEPTION
            'Refusing to reuse the PostgreSQL administrative role';
    END IF;

    SELECT oid, rolsuper, rolcreatedb, rolcreaterole, rolreplication,
           rolbypassrls, rolconfig, rolvaliduntil
    INTO requested_role
    FROM pg_roles
    WHERE rolname = requested_user;

    IF FOUND THEN
        IF requested_role.rolsuper
           OR requested_role.rolcreatedb
           OR requested_role.rolcreaterole
           OR requested_role.rolreplication
           OR requested_role.rolbypassrls
           OR requested_role.rolconfig IS NOT NULL
           OR requested_role.rolvaliduntil IS NOT NULL THEN
            RAISE EXCEPTION
                'Existing Nextcloud database role has privileged or unexpected attributes';
        END IF;

        IF EXISTS (
            SELECT 1
            FROM pg_auth_members
            WHERE member = requested_role.oid
               OR roleid = requested_role.oid
        ) THEN
            RAISE EXCEPTION
                'Existing Nextcloud database role has unexpected memberships';
        END IF;

        IF requested_lock THEN
            EXECUTE format(
                'ALTER ROLE %I NOLOGIN',
                requested_user
            );
        END IF;
    ELSE
        EXECUTE format(
            'CREATE ROLE %I NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS',
            requested_user
        );
    END IF;

    -- Existing credentials are preserved. Make-based restores keep an
    -- existing LOGIN state so the previous installation remains recoverable
    -- after a staging failure. A cluster migration may explicitly request
    -- lock_existing and keep the isolated target role NOLOGIN until finalize.
END
$victoria$;

COMMIT;
