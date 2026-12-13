#!/usr/bin/env ruby
# frozen_string_literal: true

require "csv"
require "date"
require "json"
require "net/http"
require "nokogiri"
require "optparse"
require "time"
require "uri"
require "yaml"

module GoodreadsSync
  class Error < StandardError; end

  DISPLAY_LIMIT = 12
  SHELVES = %w[currently-reading read].freeze

  module_function

  def date(value)
    return nil if value.nil? || value.strip.empty?

    Date.parse(value).iso8601
  rescue Date::Error
    Time.parse(value).to_date.iso8601
  rescue ArgumentError
    nil
  end

  def widget_uri(user_id, shelf)
    # Goodreads caches responses by widget ID, even across different shelves.
    sort = shelf == "read" ? "date_read" : "date_added"
    widget_id = "#{user_id}0#{SHELVES.index(shelf) + 1}"
    uri = URI("https://www.goodreads.com/review/custom_widget/#{user_id}.#{shelf}")
    uri.query = URI.encode_www_form(widget_id: widget_id, num_books: 30, shelf: shelf,
                                    sort: sort, order: "d", show_author: true, show_cover: true,
                                    show_title: true, show_review: false, show_rating: false)
    uri
  end

  def parse_widget(script, user_id, shelf)
    # Decode the single-quoted JS string as data. Never run the widget script.
    payload = script[/^\s*var widget_code\s*=\s*'([^\r\n]*)';?\s*$/, 1]
    raise Error, "missing widget data (unexpected page or sign-in required)" unless payload

    html = JSON.parse('"' + payload.gsub("\\'", "'") + '"')
    container = Nokogiri::HTML.fragment(html).at_css('div[class^="gr_custom_container_"]')
    header = container&.at_css('h2 a')&.[]("href")
    link = URI(header.to_s)
    unless link.is_a?(URI::HTTPS) && link.host == "www.goodreads.com" &&
           link.path.match?(%r{\A/review/list/#{Regexp.escape(user_id)}(?:-[^/]+)?\z}) &&
           URI.decode_www_form(link.query.to_s).include?(["shelf", shelf])
      raise Error, "unexpected account or shelf"
    end

    rows = container.css('div[class^="gr_custom_each_container_"]')
    layout = container.element_children.map(&:name)
    # Validate the footer even for an empty shelf to detect truncated responses.
    raise Error, "unexpected widget layout" unless layout == ["h2"] + ["div"] * rows.length + %w[br center noscript]

    raise Error, "no recognizable books" if rows.empty? && shelf != "currently-reading"

    rows.map { |row| widget_book(row, shelf) }
  rescue JSON::ParserError, URI::InvalidURIError, ArgumentError
    raise Error, "invalid widget data"
  end

  def widget_book(row, shelf)
    book = row.at_css('div[class^="gr_custom_book_container_"] a')
    title = book&.[]("title").to_s.strip
    author = row.at_css('div[class^="gr_custom_author_"] a')&.text.to_s.strip
    raise Error, "missing title or author" if title.empty? || author.empty?

    # The anchor points to a review. Only the cover filename identifies the edition.
    cover = book.at_css("img")&.[]("src").to_s
    match = cover.match(%r{
      \A(https://i\.gr-assets\.com/images/S/compressed\.photo\.goodreads\.com/books/
      \d+l/([1-9]\d*))\.(?:_S[XY]\d+(?:_S[XY]\d+)?_\.)?jpg\z
    }x)
    raise Error, "unrecognized book cover or ID for #{title}" unless match

    {
      "id" => match[2],
      "title" => title,
      "author" => author,
      "status" => shelf,
      "cover_url" => "#{match[1]}._SY475_.jpg",
      "goodreads_url" => "https://www.goodreads.com/book/show/#{match[2]}"
    }
  end

  def parse_csv(path)
    CSV.table(path, headers: true, header_converters: ->(name) { name.downcase.gsub(/\W+/, "_").to_sym }).filter_map do |row|
      shelf = row[:exclusive_shelf].to_s
      next unless SHELVES.include?(shelf)

      id = row[:book_id].to_s
      next if id.empty?

      finished_date = shelf == "read" ? date(row[:date_read].to_s) : nil
      {
        "id" => id,
        "title" => row[:title].to_s,
        "author" => row[:author].to_s,
        "status" => shelf,
        "activity_date" => finished_date || date(row[:date_added].to_s),
        "finished_date" => finished_date,
        "goodreads_url" => "https://www.goodreads.com/book/show/#{id}"
      }.compact
    end
  rescue CSV::MalformedCSVError => e
    raise Error, "invalid CSV: #{e.message}"
  end

  def request(uri)
    Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 15, max_retries: 0) do |http|
      http.get(uri.request_uri)
    end
  end

  def fetch(uri)
    attempts = 0
    begin
      attempts += 1
      response = request(uri)
      return response.body.to_s if response.is_a?(Net::HTTPSuccess)

      message = "Goodreads returned HTTP #{response.code}"
      raise Error, message unless response.code == "429" || response.is_a?(Net::HTTPServerError)

      raise IOError, message
    rescue Timeout::Error, SocketError, SystemCallError, IOError => e
      raise Error, e.message if attempts >= 3

      sleep(attempts)
      retry
    end
  end

  def widget_books(user_id, fetcher:)
    SHELVES.flat_map do |shelf|
      parse_widget(fetcher.call(widget_uri(user_id, shelf)), user_id, shelf)
    rescue Error, OpenSSL::SSL::SSLError => e
      raise Error, "#{shelf}: #{e.message}"
    end.uniq { |book| book.fetch("id") }
  end

  def normalize_csv(books)
    unique = {}
    books.each do |book|
      existing = unique[book.fetch("id")]
      unique[book.fetch("id")] = book if existing.nil? || book["status"] == "currently-reading"
    end
    unique.values.sort_by do |book|
      [book["activity_date"] ? 0 : 1, book["activity_date"] ? -Date.iso8601(book["activity_date"]).jd : 0, book["id"]]
    end
  end

  def serialized(books)
    "# Generated by scripts/sync_goodreads.rb. Do not edit.\n" + YAML.dump(books)
  end

  def write_if_changed(destination, content)
    return false if File.exist?(destination) && File.read(destination) == content

    directory = File.dirname(destination)
    Dir.mkdir(directory) unless Dir.exist?(directory)
    temporary = File.join(directory, ".#{File.basename(destination)}.tmp")
    File.write(temporary, content)
    File.rename(temporary, destination)
    true
  ensure
    File.delete(temporary) if temporary && File.exist?(temporary)
  end
end

def main(arguments, fetcher: GoodreadsSync.method(:fetch))
  options = {
    destination: File.expand_path("../site/_data/goodreads_books.yml", __dir__)
  }
  OptionParser.new do |parser|
    parser.banner = "Usage: sync_goodreads.rb [--user-id ID | --csv PATH] [--output PATH]"
    parser.on("--user-id ID", "Goodreads numeric user ID") { |value| options[:user_id] = value }
    parser.on("--csv PATH", "Import a Goodreads library export") { |value| options[:csv] = value }
    parser.on("--output PATH", "Generated YAML destination") { |value| options[:destination] = value }
  end.parse!(arguments)

  books =
    if options[:csv]
      GoodreadsSync.normalize_csv(GoodreadsSync.parse_csv(options[:csv]))
    else
      user_id = options[:user_id] || ENV["GOODREADS_USER_ID"]
      raise GoodreadsSync::Error, "GOODREADS_USER_ID is required" unless user_id&.match?(/\A\d+\z/)

      GoodreadsSync.widget_books(user_id, fetcher: fetcher)
    end

  raise GoodreadsSync::Error, "Goodreads returned no usable books" if books.empty?

  changed = GoodreadsSync.write_if_changed(
    options[:destination],
    GoodreadsSync.serialized(books.first(GoodreadsSync::DISPLAY_LIMIT))
  )
  puts changed ? "Updated #{options[:destination]}" : "Reading data is already current"
  0
rescue GoodreadsSync::Error, Errno::ENOENT, SocketError, SystemCallError => e
  warn "Goodreads sync failed: #{e.message}"
  1
end

exit main(ARGV) if $PROGRAM_NAME == __FILE__
