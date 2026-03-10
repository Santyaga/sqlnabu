SET SERVEROUTPUT ON SIZE UNLIMITED;
SET FEEDBACK OFF;

DECLARE
    -- Cursor to identify every unique BaseRegister/Object pair
    CURSOR c_objects IS
        WITH parsed_metadata AS (
            SELECT 
                -- Extract Base Register (e.g., DRACS from REQ_DRACS_BD_CHILD)
                UPPER(REGEXP_SUBSTR(REPLACE(TRIM(QUERY_TYPE), 'REQ_', ''), '[^_-]+', 1, 1)) as BASE_REG,
                -- Extracts the object name (last segment of the path)
                UPPER(REGEXP_SUBSTR(PATH, '[^.]+', 1, GREATEST(REGEXP_COUNT(PATH, '\.'), 1))) as OBJ_NAME
            FROM INFORMBROKER.SXN_FIELDS
            WHERE FIELD_TYPE NOT IN ('object', 'array') 
              AND (QUERY_TYPE LIKE 'REQ%')
        )
        SELECT DISTINCT BASE_REG, OBJ_NAME 
        FROM parsed_metadata
        WHERE OBJ_NAME IS NOT NULL
          AND OBJ_NAME NOT IN ('ROOT', 'ENVELOPE', 'HEADER', 'PAGING')
        ORDER BY BASE_REG, OBJ_NAME;

    v_table_name VARCHAR2(128);
    v_parent_tables VARCHAR2(4000);
    v_ora_type   VARCHAR2(64);
    
BEGIN
    DBMS_OUTPUT.PUT_LINE('-- DDL GENERATED: ARRAY NOTATION STRIPPING + UNIQUE COLUMN ENFORCEMENT');
    DBMS_OUTPUT.PUT_LINE('CREATE SEQUENCE SEQ_JSON_ID START WITH 1 INCREMENT BY 1;');
    DBMS_OUTPUT.PUT_LINE('');

    FOR obj IN c_objects LOOP
        -- Normalize Table Name: SCHEMA.T__OBJECT
        v_table_name := SUBSTR(obj.BASE_REG || '.T_' || '_' || obj.OBJ_NAME, 1, 40);
        
        DBMS_OUTPUT.PUT_LINE('DROP TABLE ' || v_table_name || ';');
        DBMS_OUTPUT.PUT_LINE('CREATE TABLE ' || v_table_name || ' (');
        DBMS_OUTPUT.PUT_LINE('    ID NUMBER DEFAULT SEQ_JSON_ID.NEXTVAL PRIMARY KEY,');
        DBMS_OUTPUT.PUT_LINE('    PARENT_ID NUMBER,');

        -- Inner loop: Groups by the FINAL_CLEAN_COL to merge variants like TEL_ITEM and TEL_ITEM[*]
        FOR fld IN (
            SELECT 
                FINAL_CLEAN_COL,
                CASE 
                    WHEN COUNT(DISTINCT LOWER(FIELD_TYPE)) > 1 THEN 'string'
                    WHEN MAX(LOWER(FIELD_TYPE)) LIKE '%string%' THEN 'string'
                    ELSE MAX(LOWER(FIELD_TYPE)) 
                END as FINAL_TYPE,
                MAX(FIELD_LENGTH) as MAX_LEN
            FROM (
                SELECT 
                    FIELD_TYPE,
                    FIELD_LENGTH,
                    -- THE CLEANING LOGIC:
                    -- 1. REGEXP_REPLACE removes the array notation [*] and brackets.
                    -- 2. REPLACE handles colons and quotes.
                    -- 3. CASE handles collisions with technical columns and Oracle keywords.
                    CASE 
                        WHEN UPPER(REGEXP_REPLACE(REPLACE(REPLACE(TRIM(FIELD_NAME), ':', '_'), '"', ''), '\[\*\]|\[|\]', '')) 
                        IN ('ID', 'PARENT_ID', 'CREATED_AT', 'DATE', 'NUMBER', 'LEVEL', 'TYPE', 'COMMENT', 'SELECT', 'FROM', 'GROUP', 'ORDER', 'SHARE', 'ACCESS', 'MODE', 'CHAR', 'COLUMN', 'UID') 
                        THEN UPPER(REGEXP_REPLACE(REPLACE(REPLACE(TRIM(FIELD_NAME), ':', '_'), '"', ''), '\[\*\]|\[|\]', '')) || '_VAL'
                        ELSE UPPER(REGEXP_REPLACE(REPLACE(REPLACE(TRIM(FIELD_NAME), ':', '_'), '"', ''), '\[\*\]|\[|\]', ''))
                    END as FINAL_CLEAN_COL
                FROM INFORMBROKER.SXN_FIELDS
                WHERE UPPER(REGEXP_SUBSTR(REPLACE(TRIM(QUERY_TYPE), 'REQ_', ''), '[^_-]+', 1, 1)) = obj.BASE_REG
                  AND UPPER(REGEXP_SUBSTR(PATH, '[^.]+', 1, GREATEST(REGEXP_COUNT(PATH, '\.'), 1))) = obj.OBJ_NAME
                  AND FIELD_TYPE NOT IN ('object', 'array')
            )
            GROUP BY FINAL_CLEAN_COL
        ) LOOP
            -- Type mapping: CLOB for lengths > 4000, else VARCHAR2 with CHAR semantics
            IF fld.FINAL_TYPE = 'number' THEN
                v_ora_type := 'NUMBER';
            ELSE
                IF NVL(fld.MAX_LEN, 0) > 4000 THEN
                    v_ora_type := 'CLOB';
                ELSE
                    v_ora_type := 'VARCHAR2(' || NVL(fld.MAX_LEN, 512) || ' CHAR)';
                END IF;
            END IF;

            DBMS_OUTPUT.PUT_LINE('    ' || RPAD(fld.FINAL_CLEAN_COL, 30) || ' ' || v_ora_type || ',');
        END LOOP;

        DBMS_OUTPUT.PUT_LINE('    CREATED_AT                TIMESTAMP DEFAULT CURRENT_TIMESTAMP');
        DBMS_OUTPUT.PUT_LINE(');');

        -- Parent Table identification
        SELECT LISTAGG(DISTINCT PARENT_TBL, ', ') WITHIN GROUP (ORDER BY PARENT_TBL)
        INTO v_parent_tables
        FROM (
            SELECT 
                CASE 
                    WHEN REGEXP_COUNT(PATH, '\.') >= 2 THEN 
                        'T_' || SUBSTR(UPPER(REGEXP_SUBSTR(REPLACE(TRIM(QUERY_TYPE), 'REQ_', ''), '[^_-]+', 1, 1)) || '_' || 
                        UPPER(REGEXP_SUBSTR(PATH, '[^.]+', 1, REGEXP_COUNT(PATH, '\.') - 1)), 1, 27)
                    ELSE 'ROOT_LEVEL' 
                END as PARENT_TBL
            FROM INFORMBROKER.SXN_FIELDS
            WHERE UPPER(REGEXP_SUBSTR(REPLACE(TRIM(QUERY_TYPE), 'REQ_', ''), '[^_-]+', 1, 1)) = obj.BASE_REG
              AND UPPER(REGEXP_SUBSTR(PATH, '[^.]+', 1, GREATEST(REGEXP_COUNT(PATH, '\.'), 1))) = obj.OBJ_NAME
        );

        DBMS_OUTPUT.PUT_LINE('COMMENT ON COLUMN ' || v_table_name || '.PARENT_ID IS ''Parent Tables: ' || v_parent_tables || ''';');
        DBMS_OUTPUT.PUT_LINE('');
    END LOOP;
END;
/