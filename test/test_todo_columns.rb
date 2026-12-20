require 'test_helper'

class TestTodoColumns < Minitest::Test
  TODO_FILE = File.expand_path('../tmp/prosopite_columns.yml', __dir__)

  def setup
    FileUtils.mkdir_p(File.dirname(TODO_FILE))
    FileUtils.rm_f(TODO_FILE)
    Prosopite.todo_file = TODO_FILE
    Prosopite.raise = true
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new
  end

  def teardown
    Prosopite.todo_file = nil
    Prosopite.record_todo = nil
    Prosopite.raise = nil
    Prosopite.backtrace_cleaner = nil
    FileUtils.rm_f(TODO_FILE)
  end

  def test_postgres_eager_load_uses_the_fingerprint_of_the_connection
    old = 'SELECT "legs"."id" AS t0_r0, "chairs"."id" AS t1_r0 FROM "legs" ' \
          'LEFT JOIN "chairs" ON "chairs"."id" = "legs"."chair_id" WHERE "legs"."id" = 1'
    current = old.sub('AS t0_r0', 'AS t0_r0, "legs"."chair_id" AS t0_r1').sub('= 1', '= 2')
    record(old)
    assert_equal [], scan(current)
    assert_raises(Prosopite::NPlusOneQueriesError) { scan(current.sub('LEFT JOIN', 'INNER JOIN')) }
    assert_raises(Prosopite::NPlusOneQueriesError) { scan(current.sub('WHERE "legs"."id"', 'WHERE "legs"."chair_id"')) }
    assert_raises(Prosopite::NPlusOneQueriesError) { scan(current.sub('t0_r1', 't0_r3')) }
    assert_raises(Prosopite::NPlusOneQueriesError) { scan(current.sub('"legs"."id"', '"legs"."name"')) }
    assert_raises(Prosopite::NPlusOneQueriesError) { scan(current.sub('"chairs"."id" AS t1_r0', '"legs"."id" AS t1_r0')) }
  end

  def test_mysql_eager_load_with_columns_added_between_others
    old = <<~'SQL'
      /* app */ SELECT DISTINCT 'I\'m FROM London' AS note, `chairs`.`id` AS t0_r0, `chairs`.`name` AS t0_r1 FROM `chairs`
    SQL
    record(old, 'Mysql2')
    current = old.sub('`chairs`.`name` AS t0_r1', '`chairs`.`color` AS t0_r1, `chairs`.`name` AS t0_r2')
    assert_equal [], scan(current, 'Mysql2')
    assert_raises(Prosopite::NPlusOneQueriesError) { scan(old.sub('`name`', '`color`'), 'Mysql2') }
  end

  def test_postgres_from_in_custom_expressions
    sql = <<~'SQL'
      SELECT $$a FROM b$$ AS note, E'I\'m FROM here' AS label, $tag$c FROM d$tag$ AS extra,
             "legs"."id" IS DISTINCT FROM "legs"."chair_id" AS different,
             "legs"."id" AS t0_r0 FROM "legs"
    SQL
    record(sql)
    assert_equal [], scan(sql.sub('AS t0_r0', 'AS t0_r0, "legs"."chair_id" AS t0_r1'))
  end

  def test_literal_backslash_at_the_end_of_a_standard_string
    sql = <<~'SQL'
      SELECT 'path\' AS folder, 'hello FROM space' AS note, "legs"."id" AS t0_r0 FROM "legs"
    SQL
    current = sql.sub('AS t0_r0', 'AS t0_r0, "legs"."chair_id" AS t0_r1')
    %w[PostgreSQL SQLite].each do |adapter|
      record(sql, adapter)
      assert_equal [], scan(current, adapter)
    end
  end

  def test_only_the_outer_select_of_a_cte_can_change
    sql = 'WITH ids AS (SELECT id FROM legs) SELECT "legs"."id" AS t0_r0 FROM "legs" JOIN ids USING (id)'
    record(sql)
    current = sql.sub('AS t0_r0', 'AS t0_r0, "legs"."chair_id" AS t0_r1')
    assert_equal [], scan(current)
    assert_raises(Prosopite::NPlusOneQueriesError) { scan(current.sub('FROM legs', 'FROM chairs')) }
  end

  def test_a_model_that_needs_a_tenant_for_its_table_name
    model = Class.new(Chair)
    model.column_names
    model.define_singleton_method(:table_name) { raise 'no tenant' }
    record('SELECT "legs"."id" FROM "legs"')
    assert_raises(Prosopite::NPlusOneQueriesError) { scan('SELECT "legs"."chair_id" FROM "legs"') }
  ensure
    model.singleton_class.remove_method(:table_name)
  end

  def test_explicit_selects_do_not_hide_model_loads
    model = Class.new(Chair)
    model.ignored_columns = ['other']
    model.column_names
    record('SELECT "chairs"."id" FROM "chairs"')
    assert_raises(Prosopite::NPlusOneQueriesError) { scan('SELECT "chairs"."id", "chairs"."name" FROM "chairs"') }
    assert_raises(Prosopite::NPlusOneQueriesError) { scan('SELECT "chairs"."id", "legs"."id" FROM "chairs", "legs"') }
    assert_raises(Prosopite::NPlusOneQueriesError) { scan('SELECT 1') }
  end

  def test_older_entries_without_column_metadata
    model = Class.new(Chair)
    model.ignored_columns = ['other']
    model.column_names
    current = 'SELECT "chairs"."id", "chairs"."name" FROM "chairs"'
    record('SELECT "chairs"."name" FROM "chairs"')
    entry = YAML.safe_load(File.read(TODO_FILE)).first
    entry.delete('enumerated')
    File.write(TODO_FILE, [entry].to_yaml)
    assert_raises(Prosopite::NPlusOneQueriesError) { scan(current) }

    entry['query'] = 'SELECT "chairs"."id" FROM "chairs"'
    entry['fingerprint'] = Prosopite.fingerprint(entry['query'], 'PostgreSQL')
    File.write(TODO_FILE, [entry].to_yaml)
    Prosopite.todo_file = TODO_FILE
    assert_equal [], scan(current)

    entry.delete('query')
    File.write(TODO_FILE, [entry].to_yaml)
    Prosopite.todo_file = TODO_FILE
    assert_raises(Prosopite::NPlusOneQueriesError) { scan(current) }
  end

  private

  def record(sql, adapter = 'PostgreSQL')
    Prosopite.record_todo = true
    scan(sql, adapter)
    Prosopite.record_todo = false
  end

  def scan(sql, adapter = 'PostgreSQL')
    connection = Struct.new(:adapter_name, :pool).new(adapter, nil)
    Prosopite.scan
    2.times do
      ActiveSupport::Notifications.instrument('sql.active_record', sql: sql, name: 'Load', connection: connection)
    end
    Prosopite.finish
  end
end
