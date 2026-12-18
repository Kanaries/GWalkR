library(GWalkR)

if (requireNamespace("duckdb", quietly = TRUE)) {
  first <- shiny::MockShinySession$new()
  second <- shiny::MockShinySession$new()
  rows <- data.frame(label = c("a", "b", "a"), value = c(1, 2, 3))
  one <- GWalkR:::kernel_connection(rows[1, ], first)
  two <- GWalkR:::kernel_connection(rows, second)
  settings <- DBI::dbGetQuery(two, paste(
    "SELECT current_setting('enable_external_access') AS external_access,",
    "current_setting('autoinstall_known_extensions') AS auto_install,",
    "current_setting('autoload_known_extensions') AS auto_load,",
    "current_setting('lock_configuration') AS locked"
  ))
  stopifnot(!settings$external_access, !settings$auto_install,
            !settings$auto_load, settings$locked)

  request <- function(body, token = "second", method = "POST") {
    req <- list(HTTP_X_GWALKR_TOKEN = token, REQUEST_METHOD = method,
                rook.input = list(read = function(n) charToRaw(body)))
    GWalkR:::kernel_response(two, "second", req)
  }
  raw_view <- '{"workflow":[{"type":"view","query":[{"op":"raw","fields":["*"]}]}]}'
  stopifnot(
    request(raw_view, NULL)$status == 403L,
    request(raw_view, "first")$status == 403L,
    request(raw_view, method = "GET")$status == 405L,
    request(strrep(" ", 65537L))$status == 413L,
    request('{"sql":"sample"}')$status == 400L,
    request(sub("raw", "unknown", raw_view))$status == 400L,
    request(sub("*", "missing", raw_view, fixed = TRUE))$status == 400L
  )

  first$close()
  stopifnot(!DBI::dbIsValid(one), DBI::dbIsValid(two))
  result <- request(raw_view)
  stopifnot(result$status == 200L, isTRUE(all.equal(jsonlite::fromJSON(result$content), rows)))

  chart <- '{
    "workflow": [
      {"type":"filter","filters":[{"fid":"value","rule":{"type":"range","value":[1,3]}}]},
      {"type":"view","query":[{"op":"aggregate","groupBy":["label"],
        "measures":[{"field":"value","agg":"sum","asFieldKey":"total"}]}]},
      {"type":"sort","by":["total"],"sort":"descending"}
    ], "limit":1, "offset":0
  }'
  top <- request(chart)
  stopifnot(top$status == 200L, jsonlite::fromJSON(top$content)$total == 4,
            request(sub("sum", "unknown", chart))$status == 400L,
            request(sub('offset":0', 'offset":-1', chart))$status == 400L)
  profile <- '{
    "workflow":[
      {"type":"transform","transform":[
        {"key":"bucket","expression":{"op":"bin","num":2,"params":[{"type":"field","value":"value"}]}},
        {"key":"unit","expression":{"op":"one"}}
      ]},
      {"type":"view","query":[{"op":"aggregate","groupBy":["bucket"],
        "measures":[{"field":"unit","agg":"sum","asFieldKey":"size"}]}]}
    ]
  }'
  bins <- request(profile)
  stopifnot(bins$status == 200L, sum(jsonlite::fromJSON(bins$content)$size) == 3,
            request(sub("bin", "unknown", profile))$status == 400L)
  second$close()
  stopifnot(!DBI::dbIsValid(two))
}
