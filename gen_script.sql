SET SERVEROUTPUT ON SIZE UNLIMITED;
SET FEEDBACK OFF;

DECLARE
    CURSOR c_objects IS
        WITH parsed_metadata AS (
            SELECT 
                -- РОЗШИРЕНЕ ПЕРЕЙМЕНУВАННЯ BASE_REG
                CASE 
                    WHEN QUERY_TYPE = 'REQ_EIS_PERSON' THEN 'EIS_PERSON'
                    WHEN QUERY_TYPE LIKE 'REQ_EIS_TZ%' THEN 'EIS_TZ'
                    WHEN UPPER(REGEXP_SUBSTR(REPLACE(TRIM(QUERY_TYPE), 'REQ_', ''), '[^_-]+', 1, 1)) = 'ARC'  THEN 'ARKAN'
                    WHEN UPPER(REGEXP_SUBSTR(REPLACE(TRIM(QUERY_TYPE), 'REQ_', ''), '[^_-]+', 1, 1)) = 'EIBD' THEN 'EIBDVPO'
                    ELSE UPPER(REGEXP_SUBSTR(REPLACE(TRIM(QUERY_TYPE), 'REQ_', ''), '[^_-]+', 1, 1))
                END as BASE_REG,
                QUERY_TYPE,
                PATH,
                UPPER(REGEXP_SUBSTR(PATH, '[^.]+', 1, GREATEST(REGEXP_COUNT(PATH, '\.'), 1))) as RAW_OBJ_NAME
            FROM INFORMBROKER.SXN_FIELDS
            WHERE FIELD_TYPE NOT IN ('object', 'array')  
              AND (QUERY_TYPE LIKE 'REQ%')
        ),
        specialized_metadata AS (
            SELECT DISTINCT
                BASE_REG,
                CASE 
                    WHEN RAW_OBJ_NAME = 'ACT_RECORD' AND QUERY_TYPE IN (
                        'REQ_DRACS_BD_CHILD', 'REQ_DRACS_BD_PARENTS', 'REQ_DRACS_CNG_AFTER', 
                        'REQ_DRACS_CNG_BEFORE', 'REQ_DRACS_DEA_PERSON', 'REQ_DRACS_DIV_HUSBAND', 
                        'REQ_DRACS_DIV_WIFE', 'REQ_DRACS_MAR_BRIDE', 'REQ_DRACS_MAR_FIANCE'
                    ) 
                    THEN 'ACT_RECORD_' || REGEXP_SUBSTR(QUERY_TYPE, '[^_]+$', 1, 1)
                    ELSE RAW_OBJ_NAME
                END as OBJ_NAME,
                RAW_OBJ_NAME as ORIGINAL_NAME,
                -- Початковий префікс для пошуку в SXN_FIELDS
                UPPER(REGEXP_SUBSTR(REPLACE(TRIM(QUERY_TYPE), 'REQ_', ''), '[^_-]+', 1, 1)) as ORIG_BASE_REG,
                QUERY_TYPE as ORIG_QUERY_TYPE
            FROM parsed_metadata
        )
        SELECT * FROM specialized_metadata
        WHERE OBJ_NAME IS NOT NULL
          AND OBJ_NAME NOT IN ('ROOT', 'ENVELOPE', 'HEADER', 'PAGING')
        ORDER BY BASE_REG, OBJ_NAME;

    v_table_name    VARCHAR2(128);
    v_parent_info   VARCHAR2(4000);
    v_ora_type      VARCHAR2(64);
    
BEGIN
    DBMS_OUTPUT.PUT_LINE('-- DDL GENERATED: ' || TO_CHAR(SYSDATE, 'YYYY-MM-DD HH24:MI:SS'));
    DBMS_OUTPUT.PUT_LINE('-- Mappings: ARC->ARKAN, EIBD->EIBDVPO, EIS_PERSON, EIS_TZ');
    DBMS_OUTPUT.PUT_LINE('CREATE SEQUENCE SEQ_JSON_ID START WITH 1 INCREMENT BY 1;');

    FOR obj IN c_objects LOOP
        v_table_name := SUBSTR(obj.BASE_REG || '.T_' || obj.OBJ_NAME, 1, 40);
        
        -- Збір батьківських таблиць (використовуємо ORIG_QUERY_TYPE для точності)
        SELECT LISTAGG(DISTINCT PARENT_TBL, ', ') WITHIN GROUP (ORDER BY PARENT_TBL)
        INTO v_parent_info
        FROM (
            SELECT 
                CASE 
                    WHEN REGEXP_COUNT(PATH, '\.') >= 2 THEN 
                        'T_' || UPPER(REGEXP_SUBSTR(PATH, '[^.]+', 1, REGEXP_COUNT(PATH, '\.') - 1))
                    ELSE 'ROOT_LEVEL' 
                END as PARENT_TBL
            FROM INFORMBROKER.SXN_FIELDS
            WHERE QUERY_TYPE = obj.ORIG_QUERY_TYPE
              AND UPPER(REGEXP_SUBSTR(PATH, '[^.]+', 1, GREATEST(REGEXP_COUNT(PATH, '\.'), 1))) = obj.ORIGINAL_NAME
        );

        DBMS_OUTPUT.PUT_LINE('');
        DBMS_OUTPUT.PUT_LINE('DROP TABLE ' || v_table_name || ';');
        DBMS_OUTPUT.PUT_LINE('CREATE TABLE ' || v_table_name || ' (');
        DBMS_OUTPUT.PUT_LINE('    ID NUMBER DEFAULT SEQ_JSON_ID.NEXTVAL PRIMARY KEY,');
        DBMS_OUTPUT.PUT_LINE('    PARENT_ID NUMBER,');

        -- Цикл по полях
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
                    CASE 
                        WHEN UPPER(REGEXP_REPLACE(REPLACE(REPLACE(TRIM(FIELD_NAME), ':', '_'), '"', ''), '\[\*\]|\[|\]', '')) 
                        IN ('ID', 'PARENT_ID', 'CREATED_AT', 'DATE', 'NUMBER', 'LEVEL', 'TYPE', 'COMMENT', 'SELECT', 'FROM', 'GROUP', 'ORDER', 'SHARE', 'ACCESS', 'MODE', 'CHAR', 'COLUMN', 'UID') 
                        THEN UPPER(REGEXP_REPLACE(REPLACE(REPLACE(TRIM(FIELD_NAME), ':', '_'), '"', ''), '\[\*\]|\[|\]', '')) || '_VAL'
                        ELSE UPPER(REGEXP_REPLACE(REPLACE(REPLACE(TRIM(FIELD_NAME), ':', '_'), '"', ''), '\[\*\]|\[|\]', ''))
                    END as FINAL_CLEAN_COL
                FROM INFORMBROKER.SXN_FIELDS
                WHERE QUERY_TYPE = obj.ORIG_QUERY_TYPE
                  AND UPPER(REGEXP_SUBSTR(PATH, '[^.]+', 1, GREATEST(REGEXP_COUNT(PATH, '\.'), 1))) = obj.ORIGINAL_NAME
                  AND FIELD_TYPE NOT IN ('object', 'array')
            )
            GROUP BY FINAL_CLEAN_COL
        ) LOOP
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
        DBMS_OUTPUT.PUT_LINE('COMMENT ON COLUMN ' || v_table_name || '.PARENT_ID IS ''Possible parents: ' || v_parent_info || ''';');
    END LOOP;
END;
/