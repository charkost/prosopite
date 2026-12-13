require 'test_helper'
require 'graphql'

ActiveRecord::Schema.define do
  create_table "authors", force: true do |t|
    t.string "name"
  end
  create_table "posts", force: true do |t|
    t.integer "author_id"
  end
  create_table "comments", force: true do |t|
    t.integer "author_id"
  end
end

class Author < ActiveRecord::Base
end

class Post < ActiveRecord::Base
  belongs_to :author
end

class Comment < ActiveRecord::Base
  belongs_to :author
end

class TestGraphql < Minitest::Test
  module Authored
    include GraphQL::Schema::Interface

    field :writer, 'TestGraphql::AuthorType', method: :author
  end

  class AuthorType < GraphQL::Schema::Object
    field :name, String
  end

  # A query of another source than Active Record, from the same frames for every type
  module CachedTitle
    def cached_title
      Prosopite.record_query("GET title:#{object.id}", adapter: 'Cache')
      'title'
    end
  end

  class PostType < GraphQL::Schema::Object
    implements Authored
    include CachedTitle

    field :author, AuthorType
    field :author_name, String
    field :cached_title, String

    def author_name
      object.author.name
    end
  end

  class CommentType < GraphQL::Schema::Object
    implements Authored
    include CachedTitle

    field :author, AuthorType
    field :cached_title, String
  end

  class QueryType < GraphQL::Schema::Object
    field :posts, [PostType]
    field :comments, [CommentType]
    field :author_names, [String]

    def posts
      Post.all
    end

    def comments
      Comment.all
    end

    def author_names
      Post.all.map { |post| post.author.name }
    end
  end

  # Resolves fields in fibers
  class Schema < GraphQL::Schema
    query QueryType
    use GraphQL::Dataloader
  end

  class PlainSchema < GraphQL::Schema
    query QueryType
  end

  SCHEMAS = { 'with Dataloader' => Schema, 'without Dataloader' => PlainSchema }.freeze
  AUTHORS = '{ posts { author { name } } comments { author { name } } }'.freeze
  TODO_FILE = File.expand_path('../tmp/prosopite_graphql_todo.yml', __dir__)

  def setup
    # Other tests leave it on
    Prosopite.raise = false
    Prosopite.register_adapter('Cache', fingerprint: ->(query) { query.gsub(/\d+/, '?') })
    FileUtils.mkdir_p(File.dirname(TODO_FILE))
    FileUtils.rm_f(TODO_FILE)
    # Only the frames of the application, which this file stands for
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new.tap do |cleaner|
      cleaner.add_silencer { |line| !line.include?('test/test_graphql.rb') }
    end

    3.times do |i|
      Post.create!(author: Author.create!(name: "post author #{i}"))
      Comment.create!(author: Author.create!(name: "comment author #{i}"))
    end
  end

  def teardown
    Prosopite.backtrace_cleaner = nil
    Prosopite.todo_file = nil
    Prosopite.record_todo = nil
    Prosopite.raise = nil
    FileUtils.rm_f(TODO_FILE)
    [Post, Comment, Author].each(&:delete_all)
    Prosopite.instance_variable_get(:@adapters).clear
  end

  def test_fields_that_run_the_same_queries_are_different_n_plus_ones
    SCHEMAS.each do |name, schema|
      notifications = n_plus_one_queries(schema, AUTHORS)

      assert_equal ['Comment.author', 'Post.author'], notifications.map { |n| n[:graphql_field] }.sort, name
      assert_equal [3, 3], notifications.map { |n| n[:queries].size }, name
    end
  end

  def test_message_shows_the_field
    SCHEMAS.each do |name, schema|
      notification = n_plus_one_queries(schema, '{ posts { author { name } } }').first

      assert_includes Prosopite.notification_message(notification), "GraphQL field:\n  Post.author\nCall stack:\n", name
    end
  end

  def test_call_stack_of_a_field_resolved_in_a_fiber_has_no_app_frames
    notification = n_plus_one_queries(Schema, '{ posts { author { name } } }').first

    assert_equal [], notification[:call_stack]
    assert_equal 'Post.author', notification[:graphql_field]
  end

  def test_fixes_are_of_the_records_that_the_field_is_of
    SCHEMAS.each do |name, schema|
      fixes = n_plus_one_queries(schema, AUTHORS).to_h { |n| [n[:graphql_field], n[:fixes]] }

      assert_equal(
        {
          'Post.author' => ['Post.includes(:author) where the posts are loaded, at the GraphQL field Query.posts'],
          'Comment.author' => ['Comment.includes(:author) where the comments are loaded, at the GraphQL field Query.comments']
        },
        fixes, name
      )
    end
  end

  def test_field_of_an_interface
    SCHEMAS.each do |name, schema|
      notifications = n_plus_one_queries(schema, '{ posts { writer { name } } }')

      # The records of a type that implements the interface are the ones of its field
      assert_equal ['Authored.writer'], notifications.map { |n| n[:graphql_field] }, name
      assert_equal ['Post.includes(:author) where the posts are loaded, at the GraphQL field Query.posts'],
                   notifications.first[:fixes], name
    end
  end

  def test_resolver_method_is_the_location
    SCHEMAS.each do |name, schema|
      notification = n_plus_one_queries(schema, '{ posts { authorName } }').first

      assert_equal 'Post.authorName', notification[:graphql_field], name
      assert_match(/test_graphql\.rb:\d+:in .*author_name/, notification[:call_stack].first, name)
      assert_equal ['Post.includes(:author) where the posts are loaded, at the GraphQL field Query.posts'], notification[:fixes], name
    end
  end

  def test_n_plus_one_in_a_resolver_method
    SCHEMAS.each do |name, schema|
      notification = n_plus_one_queries(schema, '{ authorNames }').first

      assert_equal 'Query.authorNames', notification[:graphql_field], name
      assert_match(/\APost\.includes\(:author\) where the posts are loaded, at .*test_graphql\.rb:\d+\z/, notification[:fixes].first, name)
    end
  end

  def test_todo_location_is_the_field
    SCHEMAS.each do |name, schema|
      FileUtils.rm_f(TODO_FILE)
      Prosopite.todo_file = TODO_FILE
      Prosopite.record_todo = true

      assert_equal [], scan { schema.execute(AUTHORS) }

      assert_equal ['Comment.author', 'Post.author'], YAML.safe_load(File.read(TODO_FILE)).map { |entry| entry['location'] }, name
    end
  end

  def test_todo_of_a_field_does_not_ignore_other_fields
    SCHEMAS.each do |name, schema|
      FileUtils.rm_f(TODO_FILE)
      Prosopite.todo_file = TODO_FILE
      Prosopite.record_todo = true
      scan { schema.execute('{ posts { author { name } } }') }
      Prosopite.record_todo = false

      assert_equal [], scan { schema.execute('{ posts { author { name } } }') }, name
      assert_equal ['Comment.author'], scan { schema.execute(AUTHORS) }.map { |n| n[:graphql_field] }, name
    end
  end

  def test_todo_location_of_a_resolver_method_is_its_file
    SCHEMAS.each do |name, schema|
      FileUtils.rm_f(TODO_FILE)
      Prosopite.todo_file = TODO_FILE
      Prosopite.record_todo = true

      scan { schema.execute('{ posts { authorName } }') }

      assert YAML.safe_load(File.read(TODO_FILE)).first['location'].end_with?('test/test_graphql.rb'), name
    end
  end

  def test_queries_of_other_sources_have_the_field
    SCHEMAS.each do |name, schema|
      notifications = n_plus_one_queries(schema, '{ posts { cachedTitle } comments { cachedTitle } }')

      assert_equal ['Comment.cachedTitle', 'Post.cachedTitle'], notifications.map { |n| n[:graphql_field] }.sort, name
      assert_equal [3, 3], notifications.map { |n| n[:queries].size }, name
    end
  end

  def test_queries_outside_fields_have_no_field
    notification = Prosopite.n_plus_one_queries { Post.all.each(&:author) }.first

    refute notification.key?(:graphql_field)
    refute_includes Prosopite.notification_message(notification), 'GraphQL field'
  end

  def test_graphql_without_current
    current = GraphQL::Current
    GraphQL.send(:remove_const, :Current)

    notifications = Prosopite.n_plus_one_queries { PlainSchema.execute(AUTHORS) }

    # As before knowing the field: one N+1, of the code that ran the operation
    assert_equal 1, notifications.size
    assert_equal 6, notifications.first[:queries].size
    refute notifications.first.key?(:graphql_field)
  ensure
    GraphQL.const_set(:Current, current)
  end

  private

  def n_plus_one_queries(schema, query)
    Prosopite.n_plus_one_queries { assert_nil schema.execute(query)['errors'] }
  end

  def scan(&block)
    Prosopite.scan
    block.call
    Prosopite.finish
  end
end
