
# frozen_string_literal: true

require "json"
require "date"
require "fileutils"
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
HOTEL_DESTINATION = ENV.fetch("HOTEL_DESTINATION", "Dresden")
HOTEL_COUNTRY = ENV.fetch("HOTEL_COUNTRY", "de")
HOTEL_ADULTS = ENV.fetch("HOTEL_ADULTS", "2")
HOTEL_CLASS = ENV.fetch("HOTEL_CLASS", "4")
HOTEL_RESULT_LIMIT = ENV.fetch("HOTEL_RESULT_LIMIT", "10").to_i
HOTEL_SEARCH_PAGES = ENV.fetch("HOTEL_SEARCH_PAGES", "1").to_i
HOTEL_PHOTO_LIMIT = ENV.fetch("HOTEL_PHOTO_LIMIT", "1").to_i
FETCH_HOTEL_PHOTOS = ENV.fetch("FETCH_HOTEL_PHOTOS", "1") == "1"
SERPAPI_DEBUG = ENV.fetch("SERPAPI_DEBUG", "1") != "0"
SERPAPI_DEBUG_STDOUT = ENV.fetch("SERPAPI_DEBUG_STDOUT", "0") == "1"
VISION_DEBUG = ENV.fetch("VISION_DEBUG", "1") != "0"
VISION_DEBUG_STDOUT = ENV.fetch("VISION_DEBUG_STDOUT", "0") == "1"
VISION_DEBUG_DIR = ENV.fetch("VISION_DEBUG_DIR", "vision_debug")

RubyLLM.configure do |config|
  config.openai_api_key = OPENAI_API_KEY
end

PROMPT = <<~PROMPT
  Analyze the attached image from a hotel listing.

  Determine whether there is a REAL coffee machine visibly present in the image.

  Important:
  - Do not infer from the hotel name, amenities, listing context, or likelihood.
  - If the image is an exterior/building facade, street view, reception area, front desk,
    lobby, restaurant, breakfast room, bar, bathroom, hallway, generic city photo, map,
    logo, or any image where no coffee machine is clearly visible, return coffee_machine: false.
  - Do not classify reception/front-desk/common-area photos as guest_room.
  - suitable_room_photo must be true only for a private guest room, suite, or in-room kitchenette.
    A suitable room photo should show private-room evidence such as a bed, bedside table,
    wardrobe, desk in a guest room, private kitchenette, or suite living area. If this evidence
    is missing, suitable_room_photo must be false.
  - Only return coffee_machine: true when a coffee machine itself is clearly visible inside a
    suitable private guest-room/suite/kitchenette context.

  Accept as coffee machines:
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
  - Cups only
  - Coffee served in a cup
  - Exterior hotel photos
  - Reception desks
  - Front desks
  - Lobby/common-area coffee service

  Return ONLY valid JSON:

  {
    "scene_type": "guest_room | kitchenette | suite | reception | lobby | restaurant | exterior | bathroom | hallway | other",
    "suitable_room_photo": true,
    "room_evidence": "Bed and bedside table are visible",
    "coffee_machine": true,
    "coffee_machine_evidence": "Black Nespresso machine visible on cabinet",
    "confidence": 0.95,
    "reason": "Black Nespresso machine visible on cabinet in a private guest room"
  }
PROMPT

COFFEE_MACHINE_SCHEMA = {
  name: "coffee_machine_detection",
  strict: true,
  schema: {
    type: "object",
    properties: {
      scene_type: {
        type: "string",
        enum: %w[guest_room kitchenette suite reception lobby restaurant exterior bathroom hallway other]
      },
      suitable_room_photo: { type: "boolean" },
      room_evidence: { type: "string" },
      coffee_machine: { type: "boolean" },
      coffee_machine_evidence: { type: "string" },
      confidence: { type: "number" },
      reason: { type: "string" }
    },
    required: %w[
      scene_type
      suitable_room_photo
      room_evidence
      coffee_machine
      coffee_machine_evidence
      confidence
      reason
    ],
    additionalProperties: false
  }
}.freeze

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
    puts "Vision request image: #{image_url}"

    response =
      RubyLLM
        .chat(model: "gpt-4.1-mini")
        .with_instructions(PROMPT)
        .with_schema(COFFEE_MACHINE_SCHEMA)
        .ask(
          "Analyze the attached image and return the structured JSON detection result.",
          with: image_url
        )

    raw_response = response.content
    parsed_response = parse_response(raw_response)

    debug(image_url, raw_response, parsed_response)

    puts "Vision result: scene=#{parsed_response["scene_type"] || "unknown"}, " \
      "suitable_room_photo=#{parsed_response["suitable_room_photo"]}, " \
      "room_evidence=#{parsed_response["room_evidence"]}, " \
      "coffee_machine=#{parsed_response["coffee_machine"]}, " \
      "coffee_machine_evidence=#{parsed_response["coffee_machine_evidence"]}, " \
      "confidence=#{parsed_response["confidence"]}, " \
      "reason=#{parsed_response["reason"]}"

    parsed_response
  rescue JSON::ParserError => e
    puts "JSON parse failed: #{e.message}"
    debug(image_url, raw_response, nil, error: e)
    nil
  rescue => e
    puts "Vision request failed: #{e.class}: #{e.message}"
    debug(image_url, defined?(raw_response) ? raw_response : nil, nil, error: e)
    nil
  end

  def self.parse_response(response_content)
    parsed_response =
      case response_content
      when Hash
        response_content
      else
        JSON.parse(response_content.to_s)
      end

    stringify_keys(parsed_response)
  end

  def self.stringify_keys(value)
    case value
    when Hash
      value.each_with_object({}) do |(key, item), result|
        result[key.to_s] = stringify_keys(item)
      end
    when Array
      value.map { |item| stringify_keys(item) }
    else
      value
    end
  end

  def self.debug(image_url, raw_response, parsed_response, error: nil)
    return unless VISION_DEBUG

    FileUtils.mkdir_p(VISION_DEBUG_DIR)

    payload = {
      image_url: image_url,
      raw_response: raw_response,
      parsed_response: parsed_response,
      error_class: error&.class&.name,
      error_message: error&.message
    }

    debug_path = File.join(VISION_DEBUG_DIR, "vision_response_#{next_debug_index}.json")
    debug_json = JSON.pretty_generate(payload)

    File.write(debug_path, debug_json)
    puts "Vision debug saved to #{debug_path}"
    puts debug_json if VISION_DEBUG_STDOUT
  end

  def self.next_debug_index
    @debug_index ||= existing_debug_indices.max.to_i
    @debug_index += 1
  end

  def self.existing_debug_indices
    Dir.glob(File.join(VISION_DEBUG_DIR, "vision_response_*.json")).filter_map do |path|
      File.basename(path).match(/vision_response_(\d+)\.json/)&.[](1)&.to_i
    end
  end
end

# ------------------------------------------------------------
# Google Hotels analyzer
# ------------------------------------------------------------

class HotelCoffeeAnalyzer
  def self.analyze(api_key:, **params)
    new(api_key: api_key).analyze(**params)
  end

  def initialize(api_key:)
    @client = SerpApi::Client.new(api_key: api_key)
  end

  def analyze(
    destination:,
    country:,
    check_in_date:,
    check_out_date:,
    adults:,
    hotel_class:,
    result_limit:,
    search_pages:,
    photo_limit:,
    fetch_hotel_photos:,
    serpapi_debug:,
    serpapi_debug_stdout:,
    results_path: "coffee_machine_results.json"
  )
    result_limit = Integer(result_limit)
    search_pages = Integer(search_pages)
    photo_limit = Integer(photo_limit)

    validate_analysis_params(
      check_in_date: check_in_date,
      check_out_date: check_out_date,
      result_limit: result_limit,
      search_pages: search_pages,
      photo_limit: photo_limit
    )

    hotels =
      fetch_star_hotels(
        destination: destination,
        country: country,
        check_in_date: check_in_date,
        check_out_date: check_out_date,
        adults: adults,
        hotel_class: hotel_class,
        result_limit: result_limit,
        search_pages: search_pages,
        serpapi_debug: serpapi_debug,
        serpapi_debug_stdout: serpapi_debug_stdout
      )

    puts
    puts "Found #{hotels.size} hotel candidate(s) for #{hotel_class}-star search"
    puts

    results =
      hotels.map do |hotel|
        analyze_hotel(
          hotel,
          photo_limit: photo_limit,
          fetch_hotel_photos: fetch_hotel_photos
        )
      end

    puts
    puts "=" * 80
    puts "FINAL RESULTS"
    puts "=" * 80

    results_json = JSON.pretty_generate(results)
    puts results_json

    File.write(results_path, results_json)

    puts
    puts "Saved to #{results_path}"

    results
  end

  private

  def validate_analysis_params(check_in_date:, check_out_date:, result_limit:, search_pages:, photo_limit:)
    if Date.iso8601(check_out_date) <= Date.iso8601(check_in_date)
      raise ArgumentError, "check_out_date must be after check_in_date"
    end

    raise ArgumentError, "result_limit must be greater than or equal to 0" if result_limit.negative?
    raise ArgumentError, "search_pages must be greater than or equal to 0" if search_pages.negative?
    raise ArgumentError, "photo_limit must be greater than or equal to 0" if photo_limit.negative?
  end

  def fetch_star_hotels(
    destination:,
    country:,
    check_in_date:,
    check_out_date:,
    adults:,
    hotel_class:,
    result_limit:,
    search_pages:,
    serpapi_debug:,
    serpapi_debug_stdout:
  )
    puts "Fetching #{destination} #{hotel_class}-star hotels from #{check_in_date} to #{check_out_date}..."

    return [] if result_limit.zero?

    params = {
      engine: "google_hotels",
      q: "#{destination} hotels",
      check_in_date: check_in_date,
      check_out_date: check_out_date,
      adults: adults,
      hotel_class: hotel_class,
      gl: country,
      hl: "en"
    }

    hotels = []

    search_pages.times do |page|
      results = @client.search(params)
      debug_serpapi_response(
        results,
        page,
        serpapi_debug: serpapi_debug,
        serpapi_debug_stdout: serpapi_debug_stdout
      )

      matching_hotels = extract_hotels(results, hotel_class: hotel_class)

      puts "Page #{page + 1}: properties: #{values_array(results, :properties).size}, ads: #{values_array(results, :ads).size}, non-matching: #{values_array(results, :non_matching_properties).size}, extracted hotels: #{matching_hotels.size}"

      hotels.concat(matching_hotels)
      hotels = deduplicate_hotels(hotels)

      break if hotels.size >= result_limit

      next_page_token =
        dig_value(results, :serpapi_pagination, :next_page_token) ||
        value(results, :next_page_token)

      break if next_page_token.to_s.empty?

      params = params.merge(next_page_token: next_page_token)
    end

    selected_hotels = hotels.first(result_limit)

    puts "Collected #{hotels.size} hotel candidate(s); selected #{selected_hotels.size}."

    selected_hotels
  end

  def deduplicate_hotels(hotels)
    hotels.uniq do |hotel|
      value(hotel, :property_token) || value(hotel, :name)
    end
  end

  def extract_hotels(results, hotel_class:)
    properties = values_array(results, :properties)
    ads = values_array(results, :ads)
    non_matching_properties = values_array(results, :non_matching_properties)

    property_hotels = properties.select { |hotel| value(hotel, :type).to_s == "hotel" }
    exact_property_hotels = property_hotels.select { |hotel| matching_star_hotel?(hotel, hotel_class: hotel_class) }

    primary_hotels = exact_property_hotels.empty? ? property_hotels : exact_property_hotels
    ad_hotels = ads.select { |hotel| matching_star_hotel?(hotel, hotel_class: hotel_class) }
    fallback_hotels = non_matching_properties.select { |hotel| value(hotel, :type).to_s == "hotel" }

    deduplicate_hotels(primary_hotels + ad_hotels + fallback_hotels)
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

  def debug_serpapi_response(results, page, serpapi_debug:, serpapi_debug_stdout:)
    return unless serpapi_debug

    debug_path = "serpapi_response_page_#{page + 1}.json"
    debug_json = JSON.pretty_generate(results)

    File.write(debug_path, debug_json)
    puts "Full SerpApi response saved to #{debug_path}"
    puts debug_json if serpapi_debug_stdout
  end

  def matching_star_hotel?(hotel, hotel_class:)
    value(hotel, :extracted_hotel_class).to_i == hotel_class.to_i ||
      value(hotel, :hotel_class).to_i == hotel_class.to_i ||
      value(hotel, :hotel_class).to_s.match?(/\b#{Regexp.escape(hotel_class.to_s)}[ -]?star\b/i)
  end

  def analyze_hotel(hotel, photo_limit:, fetch_hotel_photos:)
    puts
    puts "-" * 80
    puts value(hotel, :name)
    puts "-" * 80

    photos = fetch_hotel_photos(hotel, photo_limit: photo_limit, fetch_hotel_photos: fetch_hotel_photos)

    puts "Photos selected for analysis: #{photos.size}"

    detections = []
    photos_scanned = 0

    photos.each do |photo_url|
      puts "Analyzing #{photo_url}"
      photos_scanned += 1

      detection = CoffeeMachineDetector.detect(photo_url)
      next if detection.nil?

      detection = detection.merge("image_url" => photo_url)
      detections << detection

      if positive_detection?(detection)
        puts "Coffee machine found with sufficient confidence; stopping photo analysis for this hotel."
        break
      end
    end

    positives = detections.select { |d| positive_detection?(d) }

    {
      hotel: value(hotel, :name),
      coffee_machine_present: positives.any?,
      highest_confidence: positives.map { |d| d["confidence"] }.max,
      positive_photos: positives.count,
      photos_scanned: photos_scanned,
      detections: detections,
      evidence: positives.first(3)
    }
  rescue => e
    {
      hotel: value(hotel, :name),
      error: e.message
    }
  end

  def positive_detection?(detection)
    detection["coffee_machine"] == true &&
      detection["suitable_room_photo"] == true &&
      suitable_scene_type?(detection["scene_type"]) &&
      detection["room_evidence"].to_s.strip != "" &&
      detection["coffee_machine_evidence"].to_s.strip != "" &&
      detection["confidence"].to_f >= 0.80
  end

  def suitable_scene_type?(scene_type)
    %w[guest_room kitchenette suite].include?(scene_type.to_s)
  end

  def fetch_hotel_photos(hotel, photo_limit:, fetch_hotel_photos:)
    photos = []

    if fetch_hotel_photos
      photos.concat(fetch_room_section_photos(value(hotel, :property_token)))
    end

    photos.concat(image_urls_from(value(hotel, :images)))
    photos.uniq.first(photo_limit)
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

HotelCoffeeAnalyzer.analyze(
  api_key: SERPAPI_API_KEY,
  destination: HOTEL_DESTINATION,
  country: HOTEL_COUNTRY,
  check_in_date: CHECK_IN_DATE,
  check_out_date: CHECK_OUT_DATE,
  adults: HOTEL_ADULTS,
  hotel_class: HOTEL_CLASS,
  result_limit: HOTEL_RESULT_LIMIT,
  search_pages: HOTEL_SEARCH_PAGES,
  photo_limit: HOTEL_PHOTO_LIMIT,
  fetch_hotel_photos: FETCH_HOTEL_PHOTOS,
  serpapi_debug: SERPAPI_DEBUG,
  serpapi_debug_stdout: SERPAPI_DEBUG_STDOUT
)
