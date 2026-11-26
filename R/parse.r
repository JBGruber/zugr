#' Parse response from calls to the fahrplan endpoint
#'
#' Turns a list of raw API responses (one per page) into a tibble with one row
#' per connection. Every field is extracted with a type-stable helper, so
#' missing fields become `NA` of the right type instead of breaking the
#' parsing, and the result has the same columns even when it is empty.
#' Details about the individual legs are stored in the list column `sections`,
#' and the stops of each leg in its own list column `stops`.
#' @noRd
parse_response <- function(x) {
  connections <- purrr::map(x, "verbindungen") |>
    purrr::list_flatten()

  if (length(connections) == 0L) {
    return(parse_connection(list())[0L, ])
  }

  purrr::map(connections, parse_connection) |>
    purrr::list_rbind()
}


#' Parse a single connection (verbindung)
#' @noRd
parse_connection <- function(v) {
  sections <- parse_sections(purrr::pluck(v, "verbindungsAbschnitte"))
  n <- nrow(sections)
  rides <- sections[sections$type %in% "PUBLICTRANSPORT", ]

  out <- tibble::tibble(
    id          = pluck_chr(v, "tripId"),
    duration    = lubridate::as.duration(pluck_dbl(v, "verbindungsDauerInSeconds")),
    duration_rt = lubridate::as.duration(pluck_dbl(v, "ezVerbindungsDauerInSeconds")),
    price       = pluck_dbl(v, "angebotsPreis", "betrag"),
    currency    = pluck_chr(v, "angebotsPreis", "waehrung"),
    price_class = pluck_chr(v, "angebotsPreisKlasse"),
    changes     = pluck_int(v, "umstiegsAnzahl"),
    start       = if (n > 0L) sections$start[1L] else parse_time(NA_character_),
    end         = if (n > 0L) sections$end[n] else parse_time(NA_character_),
    start_rt    = if (n > 0L) sections$start_rt[1L] else parse_time(NA_character_),
    end_rt      = if (n > 0L) sections$end_rt[n] else parse_time(NA_character_),
    from        = if (n > 0L) sections$from[1L] else NA_character_,
    from_id     = if (n > 0L) sections$from_id[1L] else NA_character_,
    to          = if (n > 0L) sections$to[n] else NA_character_,
    to_id       = if (n > 0L) sections$to_id[n] else NA_character_,
    trains      = collapse_chr(rides$name),
    products    = collapse_chr(unique(rides$product)),
    load_1st    = parse_load(purrr::pluck(v, "auslastungsmeldungen"), "KLASSE_1"),
    load_2nd    = parse_load(purrr::pluck(v, "auslastungsmeldungen"), "KLASSE_2"),
    cancelled   = any(sections$cancelled),
    alternative = pluck_lgl(v, "isAlternativeVerbindung"),
    alert       = pluck_chr(v, "ereignisZusammenfassung", "zusammenfassung"),
    alert_level = pluck_chr(v, "ereignisZusammenfassung", "prioritaet"),
    messages    = collapse_chr(purrr::map_chr(
      purrr::pluck(v, "meldungenAsObject", .default = list()),
      pluck_chr, "nachrichtKurz"
    )),
    sections    = list(sections)
  )
  # delay at the destination; NA when there is no real-time information
  out$delay <- lubridate::as.duration(as.double(out$end_rt - out$end, units = "secs"))
  dplyr::relocate(out, "delay", .after = "end_rt")
}


#' Parse the sections (verbindungsAbschnitte) of a connection
#' @noRd
parse_sections <- function(x) {
  x <- x %||% list()
  tibble::tibble(
    idx         = purrr::map_int(x, pluck_int, "idx"),
    from        = purrr::map_chr(x, pluck_chr, "abfahrtsOrt"),
    from_id     = purrr::map_chr(x, pluck_chr, "abfahrtsOrtExtId"),
    to          = purrr::map_chr(x, pluck_chr, "ankunftsOrt"),
    to_id       = purrr::map_chr(x, pluck_chr, "ankunftsOrtExtId"),
    start       = parse_time(purrr::map_chr(x, section_time, "abfahrt")),
    end         = parse_time(purrr::map_chr(x, section_time, "ankunft")),
    start_rt    = parse_time(purrr::map_chr(x, section_time, "abfahrt", real_time = TRUE)),
    end_rt      = parse_time(purrr::map_chr(x, section_time, "ankunft", real_time = TRUE)),
    duration    = lubridate::as.duration(purrr::map_dbl(x, pluck_dbl, "abschnittsDauer")),
    duration_rt = lubridate::as.duration(purrr::map_dbl(x, pluck_dbl, "ezAbschnittsDauerInSeconds")),
    distance    = purrr::map_int(x, pluck_int, "distanz"),
    type        = purrr::map_chr(x, pluck_chr, "verkehrsmittel", "typ"),
    product     = purrr::map_chr(x, pluck_chr, "verkehrsmittel", "produktGattung"),
    category    = purrr::map_chr(x, pluck_chr, "verkehrsmittel", "kategorie"),
    name        = purrr::map_chr(x, pluck_chr, "verkehrsmittel", "name"),
    number      = purrr::map_chr(x, pluck_chr, "verkehrsmittel", "nummer"),
    line        = purrr::map_chr(x, pluck_chr, "verkehrsmittel", "linienNummer"),
    direction   = purrr::map_chr(x, pluck_chr, "verkehrsmittel", "richtung"),
    operator    = purrr::map_chr(x, section_operator),
    cancelled   = purrr::map_lgl(x, function(s) {
      isTRUE(pluck_lgl(s, "originCancelled")) ||
        isTRUE(pluck_lgl(s, "destinationCancelled"))
    }),
    attributes  = purrr::map(x, function(s) {
      collapse_attr(purrr::pluck(s, "verkehrsmittel", "zugattribute"))
    }),
    stops       = purrr::map(x, function(s) parse_stops(purrr::pluck(s, "halte")))
  )
}


#' Parse the stops (halte) of a section
#' @noRd
parse_stops <- function(x) {
  x <- x %||% list()
  tibble::tibble(
    name      = purrr::map_chr(x, pluck_chr, "name"),
    id        = purrr::map_chr(x, pluck_chr, "extId"),
    arrival   = parse_time(purrr::map_chr(x, pluck_chr, "ankunft", "sollzeit")),
    departure = parse_time(purrr::map_chr(x, pluck_chr, "abfahrt", "sollzeit")),
    arrival_rt   = parse_time(purrr::map_chr(x, pluck_chr, "ankunft", "echtzeit")),
    departure_rt = parse_time(purrr::map_chr(x, pluck_chr, "abfahrt", "echtzeit")),
    platform  = purrr::map_chr(x, pluck_chr, "gleis"),
    platform_rt  = purrr::map_chr(x, pluck_chr, "ezGleis"),
    cancelled = purrr::map_lgl(x, pluck_lgl, "cancelled")
  )
}


#' Get the arrival time of the last connection in a response (for paging)
#' @noRd
get_last <- function(x) {
  v <- utils::tail(purrr::pluck(x, "verbindungen"), 1L)
  a <- utils::tail(purrr::pluck(v, 1L, "verbindungsAbschnitte"), 1L)
  parse_time(section_time(purrr::pluck(a, 1L), "ankunft"))
}


# helpers ----------------------------------------------------------------------

#' Type-stable pluck: return a length-one vector of the given type or NA
#' @noRd
pluck_scalar <- function(x, ..., .cast, .na) {
  val <- purrr::pluck(x, ...)
  if (is.null(val) || is.list(val) || length(val) != 1L) return(.na)
  val <- suppressWarnings(.cast(val))
  if (is.na(val)) .na else val
}

pluck_chr <- function(x, ...) pluck_scalar(x, ..., .cast = as.character, .na = NA_character_)
pluck_int <- function(x, ...) pluck_scalar(x, ..., .cast = as.integer, .na = NA_integer_)
pluck_dbl <- function(x, ...) pluck_scalar(x, ..., .cast = as.double, .na = NA_real_)
pluck_lgl <- function(x, ...) pluck_scalar(x, ..., .cast = as.logical, .na = NA)


#' Planned (soll) or real-time (echtzeit) departure/arrival time of a section.
#' The API used to return abfahrtsZeitpunkt/ezAbfahrtsZeitpunkt and now returns
#' abfahrt$sollzeit/abfahrt$echtzeit; both are supported.
#' @noRd
section_time <- function(s, which = c("abfahrt", "ankunft"), real_time = FALSE) {
  which <- match.arg(which)
  out <- pluck_chr(s, which, if (real_time) "echtzeit" else "sollzeit")
  if (is.na(out)) {
    legacy <- paste0(which, "sZeitpunkt")
    if (real_time) legacy <- paste0("ez", toupper(substr(legacy, 1, 1)), substring(legacy, 2))
    out <- pluck_chr(s, legacy)
  }
  out
}


#' Parse API timestamps, which are local times in Germany
#' @noRd
parse_time <- function(x) {
  lubridate::ymd_hms(x, tz = "Europe/Berlin", quiet = TRUE)
}


#' Expected load (auslastung) for a class: 0 = unknown, 1 = low, 2 = medium,
#' 3 = high, 4 = exceptionally high, 99 = fully booked
#' @noRd
parse_load <- function(x, klasse) {
  hit <- purrr::detect(x %||% list(), function(a) identical(pluck_chr(a, "klasse"), klasse))
  pluck_int(hit, "stufe")
}


#' Name of the operating company (zugattribut with key BEF)
#' @noRd
section_operator <- function(s) {
  attr <- purrr::detect(
    purrr::pluck(s, "verkehrsmittel", "zugattribute", .default = list()),
    function(a) identical(pluck_chr(a, "key"), "BEF")
  )
  pluck_chr(attr, "value")
}


#' Train attributes (zugattribute) as a named character vector (key = value)
#' @noRd
collapse_attr <- function(x) {
  x <- x %||% list()
  stats::setNames(
    purrr::map_chr(x, pluck_chr, "value"),
    purrr::map_chr(x, pluck_chr, "key")
  )
}


#' Collapse a character vector into a single string, NA if empty
#' @noRd
collapse_chr <- function(x, sep = " | ") {
  x <- x[!is.na(x)]
  if (length(x) == 0L) NA_character_ else paste(x, collapse = sep)
}
