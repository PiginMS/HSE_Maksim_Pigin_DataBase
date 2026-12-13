-- Базы данных. Вариант 2. Учёт судебных дел в PostgreSQL.
-- UTF-8. Выполнять целиком в отдельной БД без схемы court_lab.
-- Никаких DROP. Если имя занято, создание схемы остановит транзакцию.
-- Изменения Q11–Q14 и проверки откатываются. Базовые данные сохраняются.

BEGIN;
CREATE SCHEMA court_lab;
SET LOCAL search_path = court_lab, pg_catalog;
SET LOCAL TIME ZONE 'Europe/Moscow';

-- 1. Справочники и участники. Коды присваиваются при регистрации.
CREATE TABLE districts (
    district_id integer PRIMARY KEY,
    name text NOT NULL UNIQUE CHECK (btrim(name) <> '')
);
CREATE TABLE courts (
    court_id integer PRIMARY KEY,
    district_id integer NOT NULL REFERENCES districts,
    name text NOT NULL CHECK (btrim(name) <> ''),
    UNIQUE (district_id, name)
);
CREATE TABLE categories (
    category_id integer PRIMARY KEY,
    name text NOT NULL UNIQUE CHECK (btrim(name) <> '')
);
CREATE TABLE actors (
    actor_id integer PRIMARY KEY CHECK (actor_id > 0),
    kind text NOT NULL CHECK (kind IN ('PERSON','ORG')),
    full_name text NOT NULL CHECK (btrim(full_name) <> ''),
    birth_date date CHECK (birth_date BETWEEN DATE '1900-01-01' AND CURRENT_DATE),
    reg_no text UNIQUE CHECK (reg_no ~ '^[0-9]{13}$'),
    email text CHECK (email ~ '^[^@[:space:]]+@[^@[:space:]]+[.][^@[:space:]]+$'),
    phone text CHECK (phone ~ '^[+][0-9]{10,15}$'),
    CHECK (email IS NOT NULL OR phone IS NOT NULL),
    CHECK ((kind = 'PERSON' AND birth_date IS NOT NULL AND reg_no IS NULL)
        OR (kind = 'ORG' AND birth_date IS NULL AND reg_no IS NOT NULL))
);
-- В учебном реестре e-mail персональный. Тёзки допустимы.
CREATE UNIQUE INDEX actor_email_uq ON actors (lower(email));

CREATE TABLE judges (
    judge_id integer PRIMARY KEY REFERENCES actors,
    court_id integer NOT NULL REFERENCES courts,
    badge text NOT NULL UNIQUE CHECK (btrim(badge) <> '')
);
CREATE TABLE cases (
    case_id integer PRIMARY KEY,
    docket text NOT NULL UNIQUE CHECK (btrim(docket) <> ''),
    category_id integer NOT NULL REFERENCES categories,
    judge_id integer NOT NULL REFERENCES judges,
    opened_on date NOT NULL CHECK (opened_on <= CURRENT_DATE)
);
CREATE TABLE parties (
    case_id integer NOT NULL REFERENCES cases ON DELETE CASCADE,
    actor_id integer NOT NULL REFERENCES actors,
    side text NOT NULL CHECK (side IN ('CLAIMANT','DEFENDANT')),
    PRIMARY KEY (case_id, actor_id)
);
CREATE TABLE counsel (
    case_id integer NOT NULL,
    client_id integer NOT NULL,
    lawyer_id integer NOT NULL REFERENCES actors,
    PRIMARY KEY (case_id, client_id, lawyer_id),
    FOREIGN KEY (case_id, client_id)
        REFERENCES parties (case_id, actor_id) ON DELETE CASCADE,
    CHECK (client_id <> lawyer_id)
);
CREATE TABLE hearings (
    case_id integer NOT NULL REFERENCES cases ON DELETE CASCADE,
    held_at timestamptz NOT NULL CHECK (held_at <= CURRENT_TIMESTAMP),
    summary text NOT NULL CHECK (btrim(summary) <> ''),
    PRIMARY KEY (case_id, held_at)
);
CREATE TABLE documents (
    case_id integer NOT NULL REFERENCES cases ON DELETE CASCADE,
    doc_no text NOT NULL CHECK (btrim(doc_no) <> ''),
    kind text NOT NULL CHECK (kind IN ('ORDER','DECISION','WITHDRAWAL')),
    issued_on date NOT NULL,
    registered_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    outcome text CHECK (outcome IN ('GRANT','DENY','PARTIAL')),
    body text NOT NULL CHECK (btrim(body) <> ''),
    PRIMARY KEY (case_id, doc_no),
    CHECK ((kind = 'DECISION') = (outcome IS NOT NULL)),
    CHECK (issued_on <= (registered_at AT TIME ZONE 'Europe/Moscow')::date
           AND registered_at <= CURRENT_TIMESTAMP)
);
-- Нельзя одновременно снять дело и вынести по нему решение.
CREATE UNIQUE INDEX one_final_act ON documents (case_id) WHERE kind <> 'ORDER';

-- Поиск участия в обратном направлении (Q01), фильтры Q02, Q05 и Q09.
CREATE INDEX by_party ON parties (actor_id, case_id);
CREATE INDEX by_lawyer ON counsel (lawyer_id, case_id);
CREATE INDEX by_judge ON cases (judge_id, opened_on);
CREATE INDEX by_category ON cases (category_id, opened_on);
CREATE INDEX by_decision ON documents (issued_on, case_id) WHERE kind = 'DECISION';

-- 2. Правила, затрагивающие несколько таблиц.
-- В рамках одного дела назначение и регистрационные реквизиты постоянны.
CREATE FUNCTION check_roles() RETURNS trigger LANGUAGE plpgsql
SET search_path = court_lab, pg_catalog AS $$
DECLARE
    who integer;
    presiding integer;
BEGIN
    IF TG_TABLE_NAME = 'actors' THEN
        IF NEW.kind <> OLD.kind THEN
            RAISE EXCEPTION 'Тип лица неизменяем' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
    ELSIF TG_TABLE_NAME = 'judges' THEN
        IF TG_OP = 'UPDATE' AND NEW.court_id <> OLD.court_id THEN
            RAISE EXCEPTION 'Переводы между судами вне модели' USING ERRCODE = '23514';
        END IF;
        who := NEW.judge_id;
    ELSE
        IF TG_TABLE_NAME = 'parties' AND TG_OP <> 'INSERT' THEN
            PERFORM 1 FROM cases WHERE case_id = OLD.case_id FOR UPDATE;
            IF FOUND AND EXISTS (SELECT 1 FROM documents
                    WHERE case_id = OLD.case_id AND kind <> 'ORDER') THEN
                RAISE EXCEPTION 'Состав сторон уже закрыт' USING ERRCODE = '23514';
            END IF;
            IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
            IF (NEW.case_id, NEW.actor_id, NEW.side) IS DISTINCT FROM
               (OLD.case_id, OLD.actor_id, OLD.side) THEN
                RAISE EXCEPTION 'Замените участие удалением и вставкой' USING ERRCODE = '23514';
            END IF;
        END IF;
        SELECT judge_id INTO presiding FROM cases WHERE case_id = NEW.case_id FOR UPDATE;
        IF TG_TABLE_NAME = 'parties' THEN
            IF EXISTS (SELECT 1 FROM documents
                       WHERE case_id = NEW.case_id AND kind <> 'ORDER') THEN
                RAISE EXCEPTION 'Состав сторон уже закрыт' USING ERRCODE = '23514';
            END IF;
            IF NEW.actor_id = presiding OR EXISTS (
                SELECT 1 FROM counsel WHERE case_id = NEW.case_id AND lawyer_id = NEW.actor_id
            ) THEN
                RAISE EXCEPTION 'Конфликт ролей стороны' USING ERRCODE = '23514';
            END IF;
            RETURN NEW;
        END IF;
        who := NEW.lawyer_id;
        IF EXISTS (
            SELECT 1 FROM counsel x
            JOIN parties p ON (p.case_id, p.actor_id) = (x.case_id, x.client_id)
            JOIN parties q ON (q.case_id, q.actor_id) = (NEW.case_id, NEW.client_id)
            WHERE x.case_id = NEW.case_id AND x.lawyer_id = who AND p.side <> q.side
        ) THEN
            RAISE EXCEPTION 'Нельзя представлять обе стороны' USING ERRCODE = '23514';
        END IF;
        IF who = presiding OR EXISTS (
            SELECT 1 FROM parties WHERE case_id = NEW.case_id AND actor_id = who
        ) THEN
            RAISE EXCEPTION 'Конфликт ролей адвоката' USING ERRCODE = '23514';
        END IF;
    END IF;
    IF EXISTS (SELECT 1 FROM actors WHERE actor_id = who AND kind <> 'PERSON') THEN
        RAISE EXCEPTION 'Нужно физическое лицо' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER actor_type BEFORE UPDATE OF kind ON actors
    FOR EACH ROW EXECUTE FUNCTION check_roles();
CREATE TRIGGER judge_role BEFORE INSERT OR UPDATE ON judges
    FOR EACH ROW EXECUTE FUNCTION check_roles();
CREATE TRIGGER party_role BEFORE INSERT OR UPDATE OR DELETE ON parties
    FOR EACH ROW EXECUTE FUNCTION check_roles();
CREATE TRIGGER lawyer_role BEFORE INSERT OR UPDATE ON counsel
    FOR EACH ROW EXECUTE FUNCTION check_roles();

CREATE FUNCTION check_case() RETURNS trigger LANGUAGE plpgsql
SET search_path = court_lab, pg_catalog AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF NOT EXISTS (SELECT 1 FROM documents
                       WHERE case_id = OLD.case_id AND kind <> 'ORDER') THEN
            RAISE EXCEPTION 'Открытое дело удалять нельзя' USING ERRCODE = '23514';
        END IF;
        RETURN OLD;
    END IF;
    IF (NEW.judge_id, NEW.opened_on) IS DISTINCT FROM (OLD.judge_id, OLD.opened_on) THEN
        RAISE EXCEPTION 'Назначение и дата открытия фиксированы' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER guard_case BEFORE UPDATE OR DELETE ON cases
    FOR EACH ROW EXECUTE FUNCTION check_case();

CREATE FUNCTION check_timeline() RETURNS trigger LANGUAGE plpgsql
SET search_path = court_lab, pg_catalog AS $$
DECLARE
    start_day date;
    event_day date;
    terminal boolean := false;
    previous_no text;
BEGIN
    SELECT opened_on INTO start_day FROM cases WHERE case_id = NEW.case_id FOR UPDATE;
    IF TG_TABLE_NAME = 'documents' THEN
        event_day := NEW.issued_on;
        terminal := NEW.kind <> 'ORDER';
        IF NEW.kind = 'DECISION' AND
           (SELECT count(DISTINCT side) FROM parties WHERE case_id = NEW.case_id) <> 2 THEN
            RAISE EXCEPTION 'Для решения нужны обе стороны' USING ERRCODE = '23514';
        END IF;
        IF TG_OP = 'UPDATE' AND OLD.case_id = NEW.case_id THEN
            previous_no := OLD.doc_no;
        END IF;
    ELSE
        event_day := (NEW.held_at AT TIME ZONE 'Europe/Moscow')::date;
    END IF;
    IF event_day < start_day OR EXISTS (
        SELECT 1 FROM documents WHERE case_id = NEW.case_id
          AND doc_no IS DISTINCT FROM previous_no AND kind <> 'ORDER'
          AND issued_on < event_day
    ) THEN
        RAISE EXCEPTION 'Событие за пределами дела' USING ERRCODE = '23514';
    END IF;
    IF terminal AND (EXISTS (
        SELECT 1 FROM hearings WHERE case_id = NEW.case_id
          AND (held_at AT TIME ZONE 'Europe/Moscow')::date > event_day
    ) OR EXISTS (
        SELECT 1 FROM documents WHERE case_id = NEW.case_id
          AND doc_no IS DISTINCT FROM previous_no AND issued_on > event_day
    )) THEN
        RAISE EXCEPTION 'Есть более поздние события' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER doc_dates BEFORE INSERT OR UPDATE ON documents
    FOR EACH ROW EXECUTE FUNCTION check_timeline();
CREATE TRIGGER hearing_dates BEFORE INSERT OR UPDATE ON hearings
    FOR EACH ROW EXECUTE FUNCTION check_timeline();

-- 3. Представления. Одна строка v_case на дело, в том числе открытое.
CREATE VIEW v_case AS
SELECT c.*, a.full_name AS judge_name, t.district_id,
       d.issued_on AS closed_on, d.outcome,
       d.issued_on - c.opened_on AS days,
       CASE d.kind WHEN 'DECISION' THEN 'DECIDED'
                   WHEN 'WITHDRAWAL' THEN 'WITHDRAWN' ELSE 'OPEN' END AS status
FROM cases c
JOIN judges j ON j.judge_id = c.judge_id
JOIN actors a ON a.actor_id = j.judge_id
JOIN courts t ON t.court_id = j.court_id
LEFT JOIN documents d ON d.case_id = c.case_id AND d.kind <> 'ORDER';

CREATE VIEW v_roles AS
SELECT case_id, actor_id, side AS role_name FROM parties
UNION
SELECT case_id, lawyer_id, 'LAWYER' FROM counsel
UNION
SELECT case_id, judge_id, 'JUDGE' FROM cases;

-- Полная победа определяется стороной. Частичный исход входит в знаменатель.
CREATE VIEW v_results AS
SELECT p.actor_id, p.side, v.case_id, v.category_id,
       (p.side = 'CLAIMANT' AND v.outcome = 'GRANT')
       OR (p.side = 'DEFENDANT' AND v.outcome = 'DENY') AS won
FROM parties p JOIN v_case v USING (case_id)
WHERE v.status = 'DECIDED';

-- 4. Синтетические данные. Все имена, коды и контактные данные условны.
INSERT INTO districts VALUES (1,'Северный'), (2,'Восточный'), (3,'Южный');
INSERT INTO courts VALUES (1,1,'Суд Северного округа'), (2,2,'Суд Восточного округа'),
                          (3,3,'Суд Южного округа'), (4,1,'Озёрный суд');
INSERT INTO categories VALUES (1,'Поставка'), (2,'Услуги'), (3,'Аренда');
INSERT INTO actors (actor_id, kind, full_name, birth_date, email) VALUES
 (1,'PERSON','Левина Ирина Павловна','1976-01-11','judge1@example.org'),
 (2,'PERSON','Крылов Пётр Сергеевич','1979-04-04','judge2@example.org'),
 (3,'PERSON','Орлова Дарья Ильинична','1981-12-03','judge3@example.org'),
 (4,'PERSON','Седов Юрий Романович','1980-10-12','judge4@example.org'),
 (21,'PERSON','Миронова Анна Олеговна','1990-12-12','a21@example.org'),
 (22,'PERSON','Лукин Артём Иванович','1991-04-01','a22@example.org'),
 (23,'PERSON','Лапин Павел Львович','1993-07-14','a23@example.org'),
 (24,'PERSON','Рябова Алла Денисовна','1986-08-08','a24@example.org'),
 (25,'PERSON','Сомов Иван Петрович','1995-08-12','a25@example.org'),
 (31,'PERSON','Малышева Зоя Игоревна','1983-05-07','lawyer31@example.org'),
 (32,'PERSON','Котов Антон Егорович','1985-09-01','lawyer32@example.org');
INSERT INTO actors (actor_id, kind, full_name, reg_no, email) VALUES
 (11,'ORG','ООО «Вектор»','0000000000011','o11@example.org'),
 (12,'ORG','ООО «Контур»','0000000000012','o12@example.org'),
 (13,'ORG','ООО «Линия»','0000000000013','o13@example.org'),
 (14,'ORG','АО «Маяк»','0000000000014','o14@example.org');
INSERT INTO judges VALUES (1,1,'J-01'), (2,2,'J-02'), (3,3,'J-03'), (4,4,'J-04');

-- Рабочая таблица нужна только для развёртывания примеров и исчезнет при COMMIT.
CREATE TEMP TABLE seed (
    id int, category int, judge int, age_days int, duration int,
    claimant int, defendant int, verdict text
) ON COMMIT DROP;
INSERT INTO seed VALUES
 (101,1,1,300,18,11,12,'GRANT'),
 (102,1,1,200,22,11,13,'DENY'),
 (103,1,2,150,28,12,11,'DENY'),
 (104,1,2, 66,32,13,14,'PARTIAL'),
 (105,1,3, 55,20,12,14,'GRANT'),
 (106,1,3, 25,20,13,12,'DENY'),
 (107,2,1,420,40,21,12,'GRANT'),
 (108,2,1,330,30,22,21,'DENY'),
 (109,2,2,220,18,21,11,'GRANT'),
 (110,2,2,105,12,23,13,'DENY'),
 (111,2,3, 86,16,24,11,'PARTIAL'),
 (112,2,3, 37,20,22,14,'GRANT'),
 (113,3,1,260,30,14,23,'DENY'),
 (114,3,1,114,24,11,22,'GRANT'),
 (115,3,2,184,36,23,13,'DENY'),
 (116,3,2, 19,12,13,24,'DENY'),
 (117,1,3,  9,NULL,11,12,NULL),
 (118,3,3,440,40,14,22,'GRANT'),
 (119,2,1, 18,13,22,23,'WITHDRAWAL'),
 (120,2,3,  8,NULL,25,13,NULL);
INSERT INTO cases
SELECT id, 'C-' || id, category, judge, CURRENT_DATE - age_days FROM seed;
INSERT INTO parties
SELECT id, claimant, 'CLAIMANT' FROM seed
UNION ALL SELECT id, defendant, 'DEFENDANT' FROM seed;
INSERT INTO counsel VALUES
 (101,11,31), (101,12,32), (107,21,31), (108,21,31),
 (109,21,31), (117,11,32), (118,14,31), (120,25,31);
INSERT INTO hearings
SELECT id, (CURRENT_DATE - age_days + 3) + TIME '10:00', 'Заслушаны объяснения сторон'
FROM seed;
INSERT INTO documents (case_id, doc_no, kind, issued_on, registered_at, body)
SELECT id, 'D-1', 'ORDER', CURRENT_DATE - age_days,
       (CURRENT_DATE - age_days) + TIME '14:00', 'Принять заявление к рассмотрению'
FROM seed;
INSERT INTO documents
SELECT id, 'D-2', CASE WHEN verdict = 'WITHDRAWAL' THEN 'WITHDRAWAL' ELSE 'DECISION' END,
       CURRENT_DATE - age_days + duration,
       (CURRENT_DATE - age_days + duration) + TIME '16:00',
       NULLIF(verdict, 'WITHDRAWAL'),
       CASE verdict WHEN 'GRANT' THEN 'Удовлетворить иск'
                    WHEN 'DENY' THEN 'Отказать в иске'
                    WHEN 'PARTIAL' THEN 'Удовлетворить иск частично'
                    ELSE 'Снять дело с рассмотрения' END
FROM seed WHERE verdict IS NOT NULL;
COMMIT;

-- 5. Запросы к базовому набору. Для отдельного запуска выполнить SET в этой сессии.
BEGIN;
SET LOCAL search_path = court_lab, pg_catalog;
SET LOCAL TIME ZONE 'Europe/Moscow';

-- Q01. Дела по лицу. Замените 11 на 21 для физлица, 31 для адвоката или 1 для судьи.
SELECT v.docket, a.full_name, r.role_name, v.opened_on, v.status
FROM v_roles r JOIN actors a USING (actor_id)
JOIN v_case v USING (case_id)
WHERE r.actor_id = 11
ORDER BY v.opened_on, v.case_id;

-- Q02. Текущие дела судьи 3. Для истории убрать условие по статусу.
SELECT v.docket, v.judge_name, k.name AS category, v.opened_on
FROM v_case v JOIN categories k USING (category_id)
WHERE v.judge_id = 3 AND v.status = 'OPEN'
ORDER BY v.opened_on, v.case_id;

-- Q03. Длительность в календарных днях, включая судей без решений.
SELECT j.judge_id, a.full_name, count(v.case_id) AS n,
       round(avg(v.days), 2) AS avg_days
FROM judges j JOIN actors a ON a.actor_id = j.judge_id
LEFT JOIN v_case v ON v.judge_id = j.judge_id AND v.status = 'DECIDED'
GROUP BY j.judge_id, a.full_name
ORDER BY j.judge_id;

-- Q04. Рейтинг судей по числу дел с решением по существу.
SELECT dense_rank() OVER (ORDER BY count(v.case_id) DESC) AS place,
       j.judge_id, a.full_name, count(v.case_id) AS n
FROM judges j JOIN actors a ON a.actor_id = j.judge_id
LEFT JOIN v_case v ON v.judge_id = j.judge_id AND v.status = 'DECIDED'
GROUP BY j.judge_id, a.full_name
ORDER BY place, j.judge_id;

-- Q05. Более четырёх решений за скользящий год по дату запуска включительно.
SELECT judge_id, judge_name, count(*) AS n
FROM v_case
WHERE status = 'DECIDED'
  AND closed_on > CURRENT_DATE - INTERVAL '1 year'
  AND closed_on <= CURRENT_DATE
GROUP BY judge_id, judge_name
HAVING count(*) > 4
ORDER BY n DESC, judge_id;

-- Q06. Организации, выигравшие больше половины дел о поставке.
SELECT a.actor_id, a.full_name, count(*) AS n,
       count(*) FILTER (WHERE r.won) AS wins,
       round(100.0 * avg(r.won::int), 2) AS win_pct
FROM v_results r JOIN actors a USING (actor_id)
WHERE a.kind = 'ORG' AND r.category_id = 1
GROUP BY a.actor_id, a.full_name
HAVING 2 * count(*) FILTER (WHERE r.won) > count(*)
ORDER BY wins DESC, a.actor_id;

-- Q07. Все категории с максимальным положительным числом полных отказов.
WITH totals AS (
    SELECT category_id, count(*) AS n,
           count(*) FILTER (WHERE outcome = 'DENY') AS denials
    FROM v_case WHERE status = 'DECIDED'
    GROUP BY category_id
)
SELECT k.name AS category, t.n, t.denials,
       round(100.0 * t.denials / t.n, 2) AS denial_pct
FROM totals t JOIN categories k USING (category_id)
WHERE t.denials > 0 AND t.denials = (SELECT max(denials) FROM totals)
ORDER BY t.category_id;

-- Q08. Физические лица, выигравшие все решённые дела, и судьи каждого дела.
WITH winners AS (
    SELECT actor_id FROM v_results
    GROUP BY actor_id HAVING bool_and(won)
)
SELECT a.full_name, v.docket, r.side, v.judge_name, v.closed_on
FROM winners w JOIN actors a USING (actor_id)
JOIN v_results r USING (actor_id)
JOIN v_case v USING (case_id)
WHERE a.kind = 'PERSON'
ORDER BY a.actor_id, v.closed_on, v.case_id;

-- Q09. Поступление дел за четыре последовательных периода по 90 дней.
WITH periods AS (
    SELECT CURRENT_DATE - 359 + i * 90 AS since
    FROM generate_series(0, 3) AS s(i)
), totals AS (
    SELECT k.category_id, k.name, p.since, count(c.case_id) AS n
    FROM categories k CROSS JOIN periods p
    LEFT JOIN cases c ON c.category_id = k.category_id
        AND c.opened_on BETWEEN p.since AND p.since + 89
    GROUP BY k.category_id, k.name, p.since
)
SELECT name AS category, since, since + 89 AS until_day, n,
       n - lag(n) OVER (PARTITION BY category_id ORDER BY since) AS delta
FROM totals
ORDER BY category_id, since;

-- Q10. Минимальный средний срок по категории. Не менее двух дел в каждом округе.
WITH means AS (
    SELECT category_id, district_id, count(*) AS n, avg(days) AS mean_days
    FROM v_case WHERE status = 'DECIDED'
    GROUP BY category_id, district_id HAVING count(*) >= 2
), ranked AS (
    SELECT m.*, count(*) OVER (PARTITION BY category_id) AS rivals,
           dense_rank() OVER (
               PARTITION BY category_id ORDER BY mean_days
           ) AS place
    FROM means m
)
SELECT k.name AS category, d.name AS district, r.n,
       round(r.mean_days, 2) AS avg_days, r.rivals AS districts
FROM ranked r JOIN districts d USING (district_id)
JOIN categories k USING (category_id)
WHERE r.place = 1 AND r.rivals >= 2
ORDER BY r.category_id, r.district_id;

-- 6. Примеры записи. В конце транзакции ROLLBACK восстановит набор данных.

-- Q11. Зарегистрировать физлицо и добавить соистцом в дело C-120.
WITH added AS (
    INSERT INTO actors (actor_id, kind, full_name, birth_date, email, phone)
    VALUES (26, 'PERSON', 'Белова Софья Ильинична', DATE '1996-02-15',
            'a26@example.org', '+70000000026')
    RETURNING actor_id
)
INSERT INTO parties (case_id, actor_id, side)
SELECT 120, actor_id, 'CLAIMANT' FROM added
RETURNING case_id, actor_id, side;

-- Q12. Обновить контакты по идентификатору, исключив ошибку из-за тёзок.
UPDATE actors
SET email = 'new26@example.org', phone = '+70000000126'
WHERE actor_id = 26
RETURNING actor_id, full_name, email, phone;

-- Q13. Удалить закрытое или снятое дело вместе с зависимыми записями.
DELETE FROM cases c
WHERE c.case_id = 118 AND EXISTS (
    SELECT 1 FROM documents d WHERE d.case_id = c.case_id
      AND d.kind IN ('DECISION','WITHDRAWAL')
)
RETURNING c.case_id, c.docket;

-- Q14. Зарегистрировать решение назначенного судьи 3 по открытому делу.
WITH added AS (
    INSERT INTO documents (case_id, doc_no, kind, issued_on, outcome, body)
    SELECT case_id, 'D-2', 'DECISION', CURRENT_DATE, 'GRANT',
           'Удовлетворить требование о взыскании долга'
    FROM v_case
    WHERE case_id = 117 AND judge_id = 3 AND status = 'OPEN'
    RETURNING case_id, doc_no, issued_on, outcome, body
)
SELECT a.*, c.judge_id, j.full_name AS judge_name
FROM added a JOIN cases c USING (case_id)
JOIN actors j ON j.actor_id = c.judge_id;

-- 7. Проверки. Каждый вложенный блок откатывает только ожидаемую ошибку.
-- Неожиданный успех или иной тип ошибки прерывает выполнение.
DO $checks$
BEGIN
    -- T01. Регистрация лица, привязка к делу и изменение контактов
    IF NOT EXISTS (
        SELECT 1 FROM actors JOIN parties USING (actor_id)
        WHERE actor_id = 26 AND case_id = 120 AND side = 'CLAIMANT'
          AND email = 'new26@example.org' AND phone = '+70000000126'
    ) THEN RAISE EXCEPTION 'T01'; END IF;

    -- T02. Удаление дела, решения, определения, заседания, сторон и представительства
    IF EXISTS (SELECT 1 FROM cases WHERE case_id = 118)
        OR EXISTS (SELECT 1 FROM documents WHERE case_id = 118)
        OR EXISTS (SELECT 1 FROM hearings WHERE case_id = 118)
        OR EXISTS (SELECT 1 FROM parties WHERE case_id = 118)
        OR EXISTS (SELECT 1 FROM counsel WHERE case_id = 118)
        OR (SELECT count(*) FROM actors WHERE actor_id IN (14,22,31)) <> 3
    THEN RAISE EXCEPTION 'T02'; END IF;

    -- T03. Переход открытого дела в решённое после регистрации документа
    IF NOT EXISTS (SELECT 1 FROM v_case WHERE case_id = 117 AND status = 'DECIDED'
                   AND judge_id = 3 AND outcome = 'GRANT' AND closed_on = CURRENT_DATE)
    THEN RAISE EXCEPTION 'T03'; END IF;

    -- T04. Запрет повторного номера дела
    BEGIN
        INSERT INTO cases VALUES (901,'C-101',1,1,CURRENT_DATE);
        RAISE EXCEPTION 'T04';
    EXCEPTION WHEN unique_violation THEN NULL; END;

    -- T05. Защита от второй стороны для того же лица в одном деле
    BEGIN
        INSERT INTO parties VALUES (120,25,'DEFENDANT');
        RAISE EXCEPTION 'T05';
    EXCEPTION WHEN unique_violation THEN NULL; END;

    -- T06. Запрет ссылки на отсутствующего участника
    BEGIN
        INSERT INTO parties VALUES (120,9999,'CLAIMANT');
        RAISE EXCEPTION 'T06';
    EXCEPTION WHEN foreign_key_violation THEN NULL; END;

    -- T07. Запрет регистрации раньше даты выдачи
    BEGIN
        INSERT INTO documents VALUES
          (120,'E','ORDER',CURRENT_DATE,CURRENT_TIMESTAMP - INTERVAL '1 day',NULL,'Тест');
        RAISE EXCEPTION 'T07';
    EXCEPTION WHEN check_violation THEN NULL; END;

    -- T08. Запрет регистрации в будущем
    BEGIN
        INSERT INTO documents VALUES
          (120,'E','ORDER',CURRENT_DATE,CURRENT_TIMESTAMP + INTERVAL '1 day',NULL,'Тест');
        RAISE EXCEPTION 'T08';
    EXCEPTION WHEN check_violation THEN NULL; END;

    -- T09. Запрет документа до открытия дела
    BEGIN
        INSERT INTO documents VALUES
          (120,'E','ORDER',CURRENT_DATE - 9,CURRENT_TIMESTAMP,NULL,'Тест');
        RAISE EXCEPTION 'T09';
    EXCEPTION WHEN check_violation THEN NULL; END;

    -- T10. Запрет второго итогового акта
    BEGIN
        INSERT INTO documents VALUES
          (117,'E','WITHDRAWAL',CURRENT_DATE,CURRENT_TIMESTAMP,NULL,'Тест');
        RAISE EXCEPTION 'T10';
    EXCEPTION WHEN unique_violation THEN NULL; END;

    -- T11. Запрет удаления открытого дела
    BEGIN
        DELETE FROM cases WHERE case_id = 120;
        RAISE EXCEPTION 'T11';
    EXCEPTION WHEN check_violation THEN NULL; END;

    -- T12. Запрет назначения организации судьёй
    BEGIN
        INSERT INTO judges VALUES (11,1,'J-99');
        RAISE EXCEPTION 'T12';
    EXCEPTION WHEN check_violation THEN NULL; END;

    -- T13. Запрет совмещения роли судьи и стороны в одном деле
    BEGIN
        INSERT INTO parties VALUES (120,3,'DEFENDANT');
        RAISE EXCEPTION 'T13';
    EXCEPTION WHEN check_violation THEN NULL; END;

    -- T14. Защита от представительства лица, которое не участвует в деле
    BEGIN
        INSERT INTO counsel VALUES (101,21,31);
        RAISE EXCEPTION 'T14';
    EXCEPTION WHEN foreign_key_violation THEN NULL; END;

    -- T15. Проверка снятого дела и его каскадного удаления
    DELETE FROM cases WHERE case_id = 119;
    IF NOT FOUND OR EXISTS (SELECT 1 FROM documents WHERE case_id = 119)
    THEN RAISE EXCEPTION 'T15'; END IF;

    -- T16. Защита от дублирования адреса при смене регистра
    BEGIN
        UPDATE actors SET email = 'A21@EXAMPLE.ORG' WHERE actor_id = 22;
        RAISE EXCEPTION 'T16';
    EXCEPTION WHEN unique_violation THEN NULL; END;

    -- T17. Запрет заседания после вынесения решения
    BEGIN
        INSERT INTO hearings VALUES (101,CURRENT_TIMESTAMP,'Тест');
        RAISE EXCEPTION 'T17';
    EXCEPTION WHEN check_violation THEN NULL; END;

    -- T18. Проверка вида итогового документа и исхода
    BEGIN
        INSERT INTO documents VALUES
          (120,'E','DECISION',CURRENT_DATE,CURRENT_TIMESTAMP,NULL,'Без исхода');
        RAISE EXCEPTION 'T18';
    EXCEPTION WHEN check_violation THEN NULL; END;

    -- T19. Запрет представлять истца и ответчика в одном деле
    BEGIN
        INSERT INTO counsel VALUES (120,13,31);
        RAISE EXCEPTION 'T19';
    EXCEPTION WHEN check_violation THEN NULL; END;

    -- T20. Запрет решения без второй стороны
    BEGIN
        DELETE FROM parties WHERE case_id = 120 AND actor_id = 13;
        INSERT INTO documents VALUES
          (120,'E','DECISION',CURRENT_DATE,CURRENT_TIMESTAMP,'GRANT','Тест');
        RAISE EXCEPTION 'T20';
    EXCEPTION WHEN check_violation THEN NULL; END;

    -- T21. Защита состава сторон после закрытия дела
    BEGIN
        DELETE FROM parties WHERE case_id = 101 AND actor_id = 11;
        RAISE EXCEPTION 'T21';
    EXCEPTION WHEN check_violation THEN NULL; END;
END $checks$;
SELECT 'T01–T21 OK' AS test_result;
ROLLBACK;

-- Контроль базового состояния после отката. Результат 20 / 17 / 2 / 1 / 38.
SELECT count(*) AS cases_total,
       count(*) FILTER (WHERE status = 'DECIDED') AS decided,
       count(*) FILTER (WHERE status = 'OPEN') AS active,
       count(*) FILTER (WHERE status = 'WITHDRAWN') AS withdrawn,
       (SELECT count(*) FROM court_lab.documents) AS documents_total
FROM court_lab.v_case;

