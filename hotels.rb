
# frozen_string_literal: true

require "json"
require "date"
require "dotenv/load"
require "serpapi"
require "ruby_llm"

# ------------------------------------------------------------
# Configuration
# ------------------------------------------------------------

SERPAPI_API_KEY = ENV.fetch("SERPAPI_API_KEY")
OPENAI_API_KEY  = ENV.fetch("OPENAI_API_KEY")

CHECK_IN_DATE = ENV.fetch("HOTEL_CHECK_IN_DATE") { (Date.today + 1).iso8601 }
CHECK_OUT_DATE = ENV.fetch("HOTEL_CHECK_OUT_DATE") { (Date.today + 2).iso8601 }
HOTEL_ADULTS = ENV.fetch("HOTEL_ADULTS", "2")
HOTEL_CLASS = ENV.fetch("HOTEL_CLASS", "4")
HOTEL_RESULT_LIMIT = ENV.fetch("HOTEL_RESULT_LIMIT", "20").to_i
HOTEL_SEARCH_PAGES = ENV.fetch("HOTEL_SEARCH_PAGES", "1").to_i
HOTEL_PHOTO_LIMIT = ENV.fetch("HOTEL_PHOTO_LIMIT", "1").to_i
FETCH_HOTEL_PHOTOS = ENV.fetch("FETCH_HOTEL_PHOTOS", "1") == "1"
SERPAPI_DEBUG = ENV.fetch("SERPAPI_DEBUG", "1") != "0"
SERPAPI_DEBUG_STDOUT = ENV.fetch("SERPAPI_DEBUG_STDOUT", "0") == "1"

if Date.iso8601(CHECK_OUT_DATE) <= Date.iso8601(CHECK_IN_DATE)
  abort "HOTEL_CHECK_OUT_DATE must be after HOTEL_CHECK_IN_DATE"
end

RubyLLM.configure do |config|
  config.openai_api_key = OPENAI_API_KEY
end

PROMPT = <<~PROMPT
  Analyze this hotel room image.

  Determine whether there is a REAL coffee machine visible.

  Accept:
  - Nespresso machines
  - Espresso machines
  - Pod coffee makers
  - Drip coffee machines
  - Built-in coffee stations

  Reject:
  - Electric kettles
  - Tea kettles
  - Water boilers
  - Tea trays
  - Mini bars
  - Beverage menus

  Return ONLY valid JSON:

  {
    "coffee_machine": true,
    "confidence": 0.95,
    "reason": "Black Nespresso machine visible on cabinet"
  }
PROMPT

ROOM_SECTION_NAMES = [
  "rooms",
  "room",
  "guest rooms",
  "guest room",
  "suites",
  "suite",
  "accommodation"
].freeze

# ------------------------------------------------------------
# Coffee detector
# ------------------------------------------------------------

class CoffeeMachineDetector
  def self.detect(image_url)
    response =
      RubyLLM
        .chat(model: "gpt-4.1-mini")
        .with_instructions(PROMPT)
        .ask(
          [
            {
              type: "image_url",
              image_url: image_url
            }
          ]
        )

    JSON.parse(response.content)
  rescue JSON::ParserError => e
    puts "JSON parse failed: #{e.message}"
    nil
  rescue => e
    puts "Vision request failed: #{e.class}: #{e.message}"
    nil
  end
end

# ------------------------------------------------------------
# Google Hotels analyzer
# ------------------------------------------------------------

class PragueHotelCoffeeAnalyzer
  def initialize
    @client =
      SerpApi::Client.new(
        api_key: SERPAPI_API_KEY
      )
  end

  def run
    hotels = fetch_star_hotels

    puts
    puts "Found #{hotels.size} #{HOTEL_CLASS}-star hotels"
    puts

    results =
      hotels.map do |hotel|
        analyze_hotel(hotel)
      end

    puts
    puts "=" * 80
    puts "FINAL RESULTS"
    puts "=" * 80

    puts JSON.pretty_generate(results)

    File.write(
      "coffee_machine_results.json",
      JSON.pretty_generate(results)
    )

    puts
    puts "Saved to coffee_machine_results.json"
  end

  private

  def fetch_star_hotels
    puts "Fetching Prague #{HOTEL_CLASS}-star hotels from #{CHECK_IN_DATE} to #{CHECK_OUT_DATE}..."

    params = {
      engine: "google_hotels",
      q: "Prague hotels",
      check_in_date: CHECK_IN_DATE,
      check_out_date: CHECK_OUT_DATE,
      adults: HOTEL_ADULTS,
      hotel_class: HOTEL_CLASS,
      gl: "cz",
      hl: "en"
    }

    hotels = []

    HOTEL_SEARCH_PAGES.times do |page|
      results = @client.search(params)
      debug_serpapi_response(results, page)

      matching_hotels = extract_hotels(results)

      puts "Page #{page + 1}: properties: #{values_array(results, :properties).size}, ads: #{values_array(results, :ads).size}, non-matching: #{values_array(results, :non_matching_properties).size}, extracted hotels: #{matching_hotels.size}"

      hotels.concat(matching_hotels)
      hotels = deduplicate_hotels(hotels)

      break if hotels.size >= HOTEL_RESULT_LIMIT

      next_page_token =
        dig_value(results, :serpapi_pagination, :next_page_token) ||
        value(results, :next_page_token)

      break if next_page_token.to_s.empty?

      params = params.merge(next_page_token: next_page_token)
    end

    hotels.first(HOTEL_RESULT_LIMIT)
  end

  def deduplicate_hotels(hotels)
    hotels.uniq do |hotel|
      value(hotel, :property_token) || value(hotel, :name)
    end
  end

  def extract_hotels(results)
    properties = values_array(results, :properties)
    ads = values_array(results, :ads)

    property_hotels = properties.select { |hotel| value(hotel, :type).to_s == "hotel" }
    exact_property_hotels = property_hotels.select { |hotel| matching_star_hotel?(hotel) }

    primary_hotels = exact_property_hotels.empty? ? property_hotels : exact_property_hotels
    ad_hotels = ads.select { |hotel| matching_star_hotel?(hotel) }

    deduplicate_hotels(primary_hotels + ad_hotels)
  end

  def value(hash, key)
    return nil unless hash.respond_to?(:key?)

    string_key = key.to_s
    symbol_key = key.to_sym

    if hash.key?(symbol_key)
      hash[symbol_key]
    elsif hash.key?(string_key)
      hash[string_key]
    end
  end

  def values_array(hash, key)
    Array(value(hash, key))
  end

  def dig_value(hash, *keys)
    keys.reduce(hash) do |current, key|
      value(current, key)
    end
  end

  def debug_serpapi_response(results, page)
    return unless SERPAPI_DEBUG

    debug_path = "serpapi_response_page_#{page + 1}.json"
    debug_json = JSON.pretty_generate(results)

    File.write(debug_path, debug_json)
    puts "Full SerpApi response saved to #{debug_path}"
    puts debug_json if SERPAPI_DEBUG_STDOUT
  end

  def matching_star_hotel?(hotel)
    value(hotel, :extracted_hotel_class).to_i == HOTEL_CLASS.to_i ||
      value(hotel, :hotel_class).to_i == HOTEL_CLASS.to_i ||
      value(hotel, :hotel_class).to_s.match?(/\b#{Regexp.escape(HOTEL_CLASS)}[ -]?star\b/i)
  end

  def analyze_hotel(hotel)
    puts
    puts "-" * 80
    puts value(hotel, :name)
    puts "-" * 80

    photos = fetch_hotel_photos(hotel)

    puts "Photos found: #{photos.size}"

    detections =
      photos.filter_map do |photo_url|
        puts "Analyzing #{photo_url}"

        CoffeeMachineDetector.detect(photo_url)
      end

    positives =
      detections.select do |d|
        d["coffee_machine"] == true &&
          d["confidence"].to_f >= 0.80
      end

    {
      hotel: value(hotel, :name),
      coffee_machine_present: positives.any?,
      highest_confidence: positives.map { |d| d["confidence"] }.max,
      positive_photos: positives.count,
      photos_scanned: photos.count,
      evidence: positives.first(3)
    }
  rescue => e
    {
      hotel: value(hotel, :name),
      error: e.message
    }
  end

  def fetch_hotel_photos(hotel)
    photos = []

    if FETCH_HOTEL_PHOTOS
      photos.concat(fetch_room_section_photos(value(hotel, :property_token)))
    end

    photos.concat(image_urls_from(value(hotel, :images)))
    photos.uniq.first(HOTEL_PHOTO_LIMIT)
  end

  def fetch_room_section_photos(property_token)
    return [] if property_token.nil?

    result =
      @client.search(
        engine: "google_hotels_photos",
        property_token: property_token
      )

    sections = values_array(result, :sections)

    room_sections =
      sections.select do |section|
        title = value(section, :title).to_s.downcase

        ROOM_SECTION_NAMES.any? do |name|
          title.include?(name)
        end
      end

    room_sections.flat_map do |section|
      image_urls_from(value(section, :images))
    end
  end

  def image_urls_from(images)
    Array(images).filter_map do |image|
      value(image, :original_image) ||
        value(image, :image) ||
        value(image, :thumbnail)
    end
  end
end

PragueHotelCoffeeAnalyzer.new.run
