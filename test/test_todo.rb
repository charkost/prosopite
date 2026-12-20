require 'test_helper'

class TestTodo < Minitest::Test
  TODO_FILE = File.expand_path('../tmp/prosopite_todo.yml', __dir__)

  def setup
    FileUtils.mkdir_p(File.dirname(TODO_FILE))
    FileUtils.rm_f(TODO_FILE)
    Prosopite.raise = true
    Prosopite.todo_file = TODO_FILE
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new.tap do |cleaner|
      cleaner.add_silencer { |line| line.include?('/gems/') }
    end

    # 20 chairs, 4 legs each
    chairs = create_list(:chair, 20)
    chairs.each { |c| create_list(:leg, 4, chair: c) }
  end

  def teardown
    Prosopite.raise = nil
    Prosopite.todo_file = nil
    Prosopite.record_todo = nil
    Prosopite.backtrace_cleaner = nil
    FileUtils.rm_f(TODO_FILE)
  end

  def test_record_todo
    Prosopite.record_todo = true

    assert_equal [], scan { legs_n_plus_one }

    entries = YAML.safe_load(File.read(TODO_FILE))
    assert_equal 1, entries.size
    assert_match(/\ASELECT "legs".\* FROM "legs" WHERE "legs"."chair_id" = /, entries.first['query'])
    assert entries.first['location'].end_with?('test/test_todo.rb')
    assert entries.first['fingerprint']
    assert File.read(TODO_FILE).start_with?(Prosopite::TODO_HEADER)
  end

  def test_record_todo_merges_entries
    Prosopite.record_todo = true

    scan { legs_n_plus_one }
    scan { legs_n_plus_one }
    scan { chairs_n_plus_one }

    entries = YAML.safe_load(File.read(TODO_FILE))
    assert_equal 2, entries.size
    assert_equal entries.sort_by { |e| e['fingerprint'] }, entries
  end

  def test_record_todo_from_another_process
    Prosopite.record_todo = true
    scan { legs_n_plus_one }

    # A process that read an empty file before the other one recorded the N+1
    saved = File.read(TODO_FILE)
    File.write(TODO_FILE, '')
    Prosopite.todo_file = TODO_FILE
    Prosopite.record_todo = false
    assert_raises(Prosopite::NPlusOneQueriesError) { scan { legs_n_plus_one } }
    File.write(TODO_FILE, saved)
    Prosopite.record_todo = true
    scan { legs_n_plus_one }

    assert_equal 1, YAML.safe_load(File.read(TODO_FILE)).size
    Prosopite.record_todo = false
    assert_equal [], scan { legs_n_plus_one }
  end

  def test_ignore_todo
    Prosopite.record_todo = true
    scan { legs_n_plus_one }
    Prosopite.record_todo = false

    assert_equal [], scan { legs_n_plus_one }
    assert_raises(Prosopite::NPlusOneQueriesError) { scan { chairs_n_plus_one } }
  end

  def test_enumerated_columns_after_adding_a_column
    skip 'Enumerating columns needs Rails 7+' unless ActiveRecord::Base.respond_to?(:enumerate_columns_in_select_statements)

    enumerate = ActiveRecord::Base.enumerate_columns_in_select_statements
    ActiveRecord::Base.enumerate_columns_in_select_statements = true
    Chair.reset_column_information
    Prosopite.record_todo = true
    scan { chairs_n_plus_one }
    assert_includes YAML.safe_load(File.read(TODO_FILE)).first['query'], '"chairs"."name"'
    Prosopite.record_todo = false
    assert_equal [], scan { chairs_n_plus_one }

    with_new_chair_column do
      assert_equal [], scan { chairs_n_plus_one }

      Prosopite.todo_file = TODO_FILE
      Prosopite.record_todo = true
      scan { chairs_n_plus_one }
      assert_equal 1, YAML.safe_load(File.read(TODO_FILE)).size
    end
  ensure
    ActiveRecord::Base.enumerate_columns_in_select_statements = enumerate unless enumerate.nil?
    Chair.reset_column_information
  end

  def test_eager_load_with_a_custom_select_after_adding_a_column
    expression = "COALESCE(chairs.name, 'hello FROM space', (SELECT COUNT(*) FROM legs))"
    Prosopite.record_todo = true
    scan { eager_load_chairs(expression) }
    Prosopite.record_todo = false

    with_new_chair_column do
      assert_equal [], scan { eager_load_chairs(expression) }
      assert_raises(Prosopite::NPlusOneQueriesError) { scan { eager_load_chairs('UPPER(chairs.name)') } }
    end
  end

  def test_ignored_columns_after_adding_a_column
    model = Class.new(Chair)
    model.ignored_columns = ['name']
    load_chairs = -> { Leg.last(2).each { |leg| model.optimizer_hints('hint').where(id: leg.chair_id).to_a } }
    Prosopite.record_todo = true
    scan(&load_chairs)
    Prosopite.record_todo = false

    with_new_chair_column('odd"name') do
      model.reset_column_information
      assert_equal [], scan(&load_chairs)
      assert_equal 1, Prosopite.n_plus_one_queries(&load_chairs).size
    end
  end

  def test_todo_file_that_does_not_exist
    assert_raises(Prosopite::NPlusOneQueriesError) { scan { legs_n_plus_one } }
  end

  def test_todo_entries_reload_with_the_file
    Prosopite.record_todo = true
    scan { legs_n_plus_one }
    Prosopite.record_todo = false
    assert_equal [], scan { legs_n_plus_one }

    Prosopite.todo_file = "#{TODO_FILE}.missing"
    assert_raises(Prosopite::NPlusOneQueriesError) { scan { legs_n_plus_one } }
  end

  def test_assertions_ignore_the_todo
    Prosopite.record_todo = true

    assert_equal 1, Prosopite.n_plus_one_queries { legs_n_plus_one }.size
    refute File.exist?(TODO_FILE)
  end

  def test_location_without_app_frames
    Prosopite.record_todo = true
    Prosopite.backtrace_cleaner = nil

    scan { legs_n_plus_one }

    assert_nil YAML.safe_load(File.read(TODO_FILE)).first['location']
  end

  private

  def scan(&block)
    Prosopite.scan
    block.call
    Prosopite.finish
  end

  def legs_n_plus_one
    Chair.last(20).each { |c| c.legs.first }
  end

  def chairs_n_plus_one
    Leg.last(20).each(&:chair)
  end

  def with_new_chair_column(name = :color)
    Chair.transaction do
      Chair.connection.add_column :chairs, name, :string
      Chair.reset_column_information
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    Chair.reset_column_information
  end

  def eager_load_chairs(expression)
    Leg.last(2).each do |leg|
      Leg.eager_load(:chair).select(:chair_id, "#{expression} AS label").find(leg.id)
    end
  end
end
