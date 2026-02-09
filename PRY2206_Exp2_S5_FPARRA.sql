
SET SERVEROUTPUT ON;

VARIABLE b_anio NUMBER;
EXEC :b_anio := 2025;

DECLARE
  v_anio NUMBER := :b_anio;

  TYPE t_tipos IS VARRAY(2) OF NUMBER;
  v_tipos t_tipos := t_tipos(102, 103);

  v_total_reg NUMBER := 0;
  v_proc_reg  NUMBER := 0;

  v_monto_red    NUMBER;
  v_aporte       NUMBER;
  v_porc_aporte  NUMBER;

  TYPE t_num_map IS TABLE OF NUMBER INDEX BY VARCHAR2(20);
  m_monto  t_num_map;
  m_aporte t_num_map;

  v_key       VARCHAR2(20);
  v_mes_anno  VARCHAR2(6);
  v_tipo_code NUMBER;

  e_sin_datos EXCEPTION;

  e_null_error EXCEPTION;
  PRAGMA EXCEPTION_INIT(e_null_error, -1400);

  -- Cursor 1
  CURSOR cur_trx IS
    SELECT
      c.numrun,
      c.dvrun,
      tc.nro_tarjeta,
      tr.nro_transaccion,
      tr.fecha_transaccion,
      tr.cod_tptran_tarjeta AS tipo_code,
      tr.monto_total_transaccion AS monto
    FROM cliente c
    JOIN tarjeta_cliente tc
      ON tc.numrun = c.numrun
    JOIN transaccion_tarjeta_cliente tr
      ON tr.nro_tarjeta = tc.nro_tarjeta
    WHERE EXTRACT(YEAR FROM tr.fecha_transaccion) = v_anio
      AND tr.cod_tptran_tarjeta IN (v_tipos(1), v_tipos(2))
    ORDER BY tr.fecha_transaccion ASC, c.numrun ASC;

  -- Cursor 2 (param)
  CURSOR cur_tramo(p_monto NUMBER) IS
    SELECT porc_aporte_sbif
      FROM tramo_aporte_sbif
     WHERE p_monto BETWEEN tramo_inf_av_sav AND tramo_sup_av_sav;

  -- Texto tipo (NVARCHAR2) para evitar ORA-12704
  v_tipo_txt VARCHAR2(50);

BEGIN
  IF v_anio IS NULL THEN
    RAISE_APPLICATION_ERROR(-20001, 'Debe asignar :b_anio antes de ejecutar.');
  END IF;

  DBMS_OUTPUT.PUT_LINE('INICIO | anio='||v_anio||' | tipos=102,103');

  EXECUTE IMMEDIATE 'TRUNCATE TABLE DETALLE_APORTE_SBIF';
  EXECUTE IMMEDIATE 'TRUNCATE TABLE RESUMEN_APORTE_SBIF';
  DBMS_OUTPUT.PUT_LINE('TRUNCATE OK (DETALLE/RESUMEN)');

  SELECT COUNT(*)
    INTO v_total_reg
    FROM transaccion_tarjeta_cliente
   WHERE EXTRACT(YEAR FROM fecha_transaccion) = v_anio
     AND cod_tptran_tarjeta IN (v_tipos(1), v_tipos(2));

  DBMS_OUTPUT.PUT_LINE('TOTAL A PROCESAR='||v_total_reg);

  IF v_total_reg = 0 THEN
    RAISE e_sin_datos;
  END IF;

  -- ------------------------------------------------------------
  -- Proceso principal: recorre transacciones del año (DETALLE)
  -- ------------------------------------------------------------
  FOR r IN cur_trx LOOP
    v_proc_reg := v_proc_reg + 1;

    IF MOD(v_proc_reg, 200) = 0 THEN
      DBMS_OUTPUT.PUT_LINE('PROGRESO | '||v_proc_reg||' / '||v_total_reg);
    END IF;

    v_monto_red := ROUND(r.monto, 0);

    v_porc_aporte := NULL;
    OPEN cur_tramo(v_monto_red);
    FETCH cur_tramo INTO v_porc_aporte;

    IF cur_tramo%NOTFOUND THEN
      CLOSE cur_tramo;

      DBMS_OUTPUT.PUT_LINE(
        'ERROR (NO_DATA_FOUND): Sin tramo para monto_red='||v_monto_red||
        ' | TRX='||r.nro_transaccion||
        ' | RUN='||r.numrun||'-'||r.dvrun||
        ' | TIPO_CODE='||r.tipo_code
      );

      RAISE NO_DATA_FOUND;
    END IF;

    CLOSE cur_tramo;

    v_aporte := ROUND(v_monto_red * (v_porc_aporte/100), 0);

    -- Construcción consistente en NVARCHAR2 (evita ORA-12704)
    v_tipo_txt :=
      CASE r.tipo_code
        WHEN 102 THEN 'Avance en Efectivo'
        WHEN 103 THEN UNISTR('S\00FAper Avance en Efectivo')
        ELSE 'DESCONOCIDO'
      END;

    DBMS_OUTPUT.PUT_LINE(
      'Iter '||v_proc_reg||
      ' | RUN='||r.numrun||'-'||r.dvrun||
      ' | TIPO='||v_tipo_txt|| -- solo para mostrar
      ' | MONTO='||r.monto||
      ' | RED='||v_monto_red||
      ' | %='||v_porc_aporte||
      ' | APORTE='||v_aporte
    );

    INSERT INTO detalle_aporte_sbif
      (numrun, dvrun, nro_tarjeta, nro_transaccion, fecha_transaccion,
       tipo_transaccion, monto_transaccion, aporte_sbif)
    VALUES
      (r.numrun, r.dvrun, r.nro_tarjeta, r.nro_transaccion, r.fecha_transaccion,
       v_tipo_txt, v_monto_red, v_aporte);

    v_mes_anno := TO_CHAR(r.fecha_transaccion, 'MMYYYY');
    v_key := v_mes_anno || '|' || LPAD(TO_CHAR(r.tipo_code), 3, '0');

    -- Acumulación RESUMEN (evita NO_DATA_FOUND por clave nueva)
    IF m_monto.EXISTS(v_key) THEN
      m_monto(v_key)  := m_monto(v_key)  + v_monto_red;
      m_aporte(v_key) := m_aporte(v_key) + v_aporte;
    ELSE
      m_monto(v_key)  := v_monto_red;
      m_aporte(v_key) := v_aporte;
    END IF;
  END LOOP;

  -- ------------------------------------------------------------
  -- Volcado a RESUMEN: inserta acumulados en orden (MMYYYY|TTT)
  -- ------------------------------------------------------------
  v_key := m_monto.FIRST;
  WHILE v_key IS NOT NULL LOOP
    v_mes_anno  := SUBSTR(v_key, 1, 6);
    v_tipo_code := TO_NUMBER(SUBSTR(v_key, INSTR(v_key,'|')+1));

    v_tipo_txt :=
      CASE v_tipo_code
        WHEN 102 THEN 'Avance en Efectivo'
        WHEN 103 THEN UNISTR('S\00FAper Avance en Efectivo')
        ELSE 'DESCONOCIDO'
      END;

    INSERT INTO resumen_aporte_sbif
      (mes_anno, tipo_transaccion, monto_total_transacciones, aporte_total_abif)
    VALUES
      (v_mes_anno,
       v_tipo_txt,
       m_monto(v_key),
       m_aporte(v_key));

    DBMS_OUTPUT.PUT_LINE(
      'RESUMEN | '||v_mes_anno||
      ' | tipo='||v_tipo_txt||
      ' | monto='||m_monto(v_key)||
      ' | aporte='||m_aporte(v_key)
    );

    v_key := m_monto.NEXT(v_key);
  END LOOP;

  DBMS_OUTPUT.PUT_LINE('FIN | total='||v_total_reg||' | procesadas='||v_proc_reg);

  IF v_proc_reg = v_total_reg THEN
    COMMIT;
    DBMS_OUTPUT.PUT_LINE('COMMIT OK');
  ELSE
    ROLLBACK;
    DBMS_OUTPUT.PUT_LINE('ROLLBACK (mismatch)');
  END IF;

EXCEPTION
  WHEN e_sin_datos THEN
    DBMS_OUTPUT.PUT_LINE('EXC (USUARIO): Sin transacciones 102/103 para anio '||v_anio);
    ROLLBACK;

  WHEN NO_DATA_FOUND THEN
    DBMS_OUTPUT.PUT_LINE('EXC (NO_DATA_FOUND): Falta tramo/dato requerido.');
    ROLLBACK;
    RAISE;

  WHEN e_null_error THEN
    DBMS_OUTPUT.PUT_LINE('EXC (-01400): NULL no permitido en inserción.');
    ROLLBACK;
    RAISE;

  WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('EXC (OTHERS): '||SQLERRM);
    ROLLBACK;
    RAISE;
END;
/

-- ===== Validación (como el ejemplo) =====
SELECT *
  FROM detalle_aporte_sbif
 ORDER BY fecha_transaccion, numrun;

SELECT *
  FROM resumen_aporte_sbif
 ORDER BY mes_anno, tipo_transaccion;
 
