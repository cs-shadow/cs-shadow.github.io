# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../scripts/sync_goodreads"

class SyncGoodreadsTest < Minitest::Test
  def fixture(name, **fields)
    format(File.read(File.join(__dir__, "fixtures", "#{name}.html")), fields)
  end

  def widget(shelf, ids)
    rows = ids.map { |id| fixture("widget_book", id: id) }.join
    html = fixture("widget", shelf: shelf, rows: rows)
    escaped = JSON.generate(html)[1...-1].gsub("'") { "\\'" }.gsub("</") { "<\\/" }
    "  var widget_code = '#{escaped}'\n  document.write(widget_code)"
  end

  def parse(script, shelf = "read")
    GoodreadsSync.parse_widget(script, "42", shelf)
  end

  def test_widget_metadata_and_escaping
    book = parse(widget("read", [123])).first
    assert_equal "123", book.fetch("id")
    assert_equal "Reader's & Writer’s Guide", book.fetch("title")
    assert_equal "Renée Example", book.fetch("author")
    assert_equal "read", book.fetch("status")
    assert_equal "https://www.goodreads.com/book/show/123", book.fetch("goodreads_url")
    assert_match %r{/123\._SY475_\.jpg$}, book.fetch("cover_url")
    refute book.key?("activity_date")
    refute book.key?("finished_date")
  end

  def test_rejects_wrong_account_shelf_missing_metadata_and_ambiguous_ids
    valid = widget("read", [123, 456])
    [valid.sub("42-reader", "421-reader"), valid.sub("shelf=read", "shelf=other"),
     valid.sub("gr_custom_author_", "unknown_"), valid.sub("title=", "data-title="),
     valid.sub("123._SX", "unknown._SX"), valid.sub("i.gr-assets.com", "example.com"),
     valid.sub("gr_custom_each_container_", "unknown_"), valid.sub("<h2", "<h3"),
     "<title>Sign in</title>", "", "var widget_code = '\\x00'", "var widget_code = '"].each do |bad|
      assert_raises(GoodreadsSync::Error) { parse(bad) }
    end
  end

  def test_only_recognizable_empty_current_shelf_is_allowed
    empty = widget("currently-reading", [])
    assert_empty parse(empty, "currently-reading")
    assert_raises(GoodreadsSync::Error) { parse(empty.sub("center", "section"), "currently-reading") }
    assert_raises(GoodreadsSync::Error) { parse(widget("read", [])) }
  end

  def test_widget_requests_have_distinct_ids_and_descending_shelf_sorts
    queries = GoodreadsSync::SHELVES.map do |shelf|
      uri = GoodreadsSync.widget_uri("42", shelf)
      query = URI.decode_www_form(uri.query).to_h
      assert_equal shelf, query.fetch("shelf")
      assert_equal "30", query.fetch("num_books")
      assert_equal "d", query.fetch("order")
      query
    end
    assert_equal %w[date_added date_read], queries.map { |q| q.fetch("sort") }
    refute_equal queries.first.fetch("widget_id"), queries.last.fetch("widget_id")
  end

  def test_sync_keeps_widget_order_deduplicates_limits_and_skips_unchanged_writes
    Dir.mktmpdir do |dir|
      path = File.join(dir, "books.yml")
      fetcher = lambda do |uri|
        shelf = URI.decode_www_form(uri.query).to_h.fetch("shelf")
        widget(shelf, shelf == "read" ? (1..15).to_a : [20, 2])
      end
      run_sync = -> { main(["--user-id", "42", "--output", path], fetcher: fetcher) }
      capture_io { assert_equal 0, run_sync.call }
      books = YAML.safe_load_file(path)
      assert_equal %w[20 2 1 3 4 5 6 7 8 9 10 11], books.map { |b| b.fetch("id") }
      assert_equal "currently-reading", books[1].fetch("status")
      original = File.stat(path)
      capture_io { assert_equal 0, run_sync.call }
      assert_equal original.ino, File.stat(path).ino
    end
  end

  def test_second_shelf_failure_preserves_previous_output
    Dir.mktmpdir do |dir|
      path = File.join(dir, "books.yml")
      File.write(path, "last successful data\n")
      fetcher = ->(_uri) { widget("currently-reading", [1]) }
      _, error = capture_io do
        assert_equal 1, main(["--user-id", "42", "--output", path], fetcher: fetcher)
      end
      assert_includes error, "read: unexpected account or shelf"
      assert_equal "last successful data\n", File.read(path)
    end
  end

  def test_transient_failures_retry_only_three_times
    client = GoodreadsSync.clone
    responses = [Net::HTTPServiceUnavailable.new("1.1", "503", ""), Net::ReadTimeout.new,
                 Net::HTTPTooManyRequests.new("1.1", "429", ""), Net::HTTPNotFound.new("1.1", "404", "")]
    client.define_singleton_method(:sleep) { |_| }
    client.define_singleton_method(:request) do |_|
      result = responses.shift
      raise result if result.is_a?(Exception)

      result
    end
    assert_match(/429/, assert_raises(GoodreadsSync::Error) { client.fetch(nil) }.message)
    assert_match(/404/, assert_raises(GoodreadsSync::Error) { client.fetch(nil) }.message)
  end

  def test_csv_preserves_activity_order_and_dates
    Dir.mktmpdir do |dir|
      csv = File.join(dir, "library.csv")
      path = File.join(dir, "books.yml")
      File.write(csv, <<~CSV)
        Book Id,Title,Author,Exclusive Shelf,Date Added,Date Read
        10,First,A,currently-reading,2026/01/02,
        20,Second,B,read,2025/12/01,2026/01/03
        30,Third,C,to-read,2026/02/01,
      CSV
      capture_io { assert_equal 0, main(["--csv", csv, "--output", path]) }
      books = YAML.safe_load_file(path)
      assert_equal %w[20 10], books.map { |b| b.fetch("id") }
      assert_equal "2026-01-03", books.first.fetch("finished_date")
      assert_equal "2026-01-02", books.last.fetch("activity_date")
    end
  end
end
