# Hotel Coffee Machine Finder

A Ruby script that searches Google Hotels through SerpApi, fetches hotel room photos, and uses a vision-capable LLM through RubyLLM/OpenAI to detect whether a private hotel room appears to include a real coffee machine. You can also read the associated post [Categorizing hotels using Google Hotels images](https://serpapi.com/blog/categorizing-hotels-google-hotels-images)

## What it does

1. Searches hotels for a destination using SerpApi's `google_hotels` engine.
2. Extracts hotel candidates from `properties`, `ads`, and `non_matching_properties`.
3. Uses each hotel's `property_token` to fetch photo sections via `google_hotels_photos`.
4. Prioritizes room-related photo sections such as rooms, guest rooms, suites, and accommodation.
5. Sends selected image URLs to RubyLLM with a structured JSON schema.
6. Stops scanning photos for a hotel once it finds a sufficiently confident coffee-machine match.
7. Writes final results to `coffee_machine_results.json`.

## Requirements

Create a `.env` file with:

```sh
SERPAPI_API_KEY=your_serpapi_key
OPENAI_API_KEY=your_openai_key
```

The script requires the Ruby gems used in `hotels.rb`, including:

- `dotenv`
- `serpapi`
- `ruby_llm`

## Run

```sh
ruby hotels.rb
```

Default search is for 4-star hotels in Dresden.

## Common configuration

You can override behavior with environment variables:

```sh
HOTEL_DESTINATION=Dresden \
HOTEL_COUNTRY=de \
HOTEL_CLASS=5 \
HOTEL_RESULT_LIMIT=10 \
HOTEL_SEARCH_PAGES=2 \
HOTEL_PHOTO_LIMIT=10 \
ruby hotels.rb
```

Useful variables:

| Variable | Default | Description |
|---|---:|---|
| `HOTEL_DESTINATION` | `Dresden` | Hotel search destination. |
| `HOTEL_COUNTRY` | `de` | Google country parameter used by SerpApi. |
| `HOTEL_CHECK_IN_DATE` | tomorrow | Check-in date. |
| `HOTEL_CHECK_OUT_DATE` | day after tomorrow | Check-out date. |
| `HOTEL_ADULTS` | `2` | Number of adults. |
| `HOTEL_CLASS` | `4` | Hotel star class filter. |
| `HOTEL_RESULT_LIMIT` | `10` | Number of hotel candidates to analyze. |
| `HOTEL_SEARCH_PAGES` | `1` | Maximum SerpApi hotel-search pages to fetch. |
| `HOTEL_PHOTO_LIMIT` | `1` | Maximum photos to analyze per hotel. |
| `FETCH_HOTEL_PHOTOS` | `1` | Whether to call `google_hotels_photos`. |
| `SERPAPI_DEBUG` | `1` | Save raw SerpApi hotel-search responses. |
| `VISION_DEBUG` | `1` | Save raw vision-model responses. |

## Output

Final structured results are written to:

```text
coffee_machine_results.json
```

Debug files may also be written to:

```text
serpapi_response_page_1.json
vision_debug/vision_response_N.json
```
