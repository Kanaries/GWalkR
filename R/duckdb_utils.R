kernel_connection <- function(data, session) {
  con <- dbConnect(duckdb::duckdb())
  session$onSessionEnded(function() dbDisconnect(con))
  dbExecute(con, "SET enable_external_access = false")
  dbExecute(con, "SET autoinstall_known_extensions = false")
  dbExecute(con, "SET autoload_known_extensions = false")
  dbExecute(con, "SET lock_configuration = true")
  dbWriteTable(con, "gwalkr_mid_table", as.data.frame(data))
  con
}

kernel_filter <- function(filter, field, bind) {
  col <- field(filter$fid)
  rule <- filter$rule
  values <- rule$value
  if (identical(rule$type, "regexp")) {
    stopifnot(is.character(values), length(values) == 1L)
    flag <- if (isTRUE(rule$caseSensitive)) "'c'" else "'i'"
    return(sprintf("regexp_matches(CAST(%s AS VARCHAR), %s, %s)", col, bind(values), flag))
  }
  stopifnot(is.list(values), length(values) <= 1000L)
  if (rule$type %in% c("range", "temporal range")) {
    stopifnot(length(values) == 2L)
    if (rule$type == "temporal range") col <- sprintf("epoch_ms(%s)", col)
    terms <- c(
      if (!is.null(values[[1]])) paste(col, ">=", bind(values[[1]])),
      if (!is.null(values[[2]])) paste(col, "<=", bind(values[[2]]))
    )
    return(paste(c("TRUE", terms), collapse = " AND "))
  }
  stopifnot(rule$type %in% c("one of", "not in"))
  missing <- vapply(values, is.null, logical(1))
  terms <- if (any(missing)) paste(col, "IS NULL") else "FALSE"
  if (any(!missing)) {
    params <- vapply(values[!missing], bind, character(1))
    terms <- c(terms, sprintf("COALESCE(%s IN (%s), FALSE)", col, paste(params, collapse = ", ")))
  }
  paste0(if (rule$type == "not in") "NOT ", "(", paste(terms, collapse = " OR "), ")")
}

# Graphic Walker uses these two transforms for numeric column profiles.
kernel_transform <- function(transform, field, identifier, bind) {
  expr <- transform$expression
  alias <- identifier(transform$key)
  if (identical(expr$op, "one")) return(paste("1 AS", alias))
  stopifnot(identical(expr$op, "bin"), length(expr$params) == 1L,
            identical(expr$params[[1]]$type, "field"))
  col <- field(expr$params[[1]]$value)
  n <- expr$num
  stopifnot(is.numeric(n), length(n) == 1L, n >= 1, n <= 1000, n == floor(n))
  bins <- bind(n)
  low <- sprintf("min(CAST(%s AS DOUBLE)) OVER ()", col)
  high <- sprintf("max(CAST(%s AS DOUBLE)) OVER ()", col)
  width <- sprintf("((%s - %s) / %s)", high, low, bins)
  index <- sprintf("least(%s - 1, floor((%s - %s) / nullif(%s, 0)))", bins, col, low, width)
  start <- sprintf("(%s + %s * %s)", low, index, width)
  sprintf("CASE WHEN %s IS NOT NULL THEN [%s, %s + %s] END AS %s",
          col, start, start, width, alias)
}

kernel_query <- function(con, payload) {
  steps <- payload[["workflow"]]
  stopifnot(is.list(steps), length(steps) > 0L, length(steps) <= 16L)
  params <- list()
  bind <- function(value) {
    stopifnot(is.atomic(value), length(value) == 1L, !is.na(value))
    params[[length(params) + 1L]] <<- value
    paste0("$", length(params))
  }
  identifier <- function(name) {
    stopifnot(is.character(name), length(name) == 1L, nzchar(name))
    as.character(dbQuoteIdentifier(con, name))
  }
  fields <- dbListFields(con, "gwalkr_mid_table")
  field <- function(name) {
    stopifnot(name %in% fields)
    identifier(name)
  }
  columns <- function(x) vapply(x, field, character(1), USE.NAMES = FALSE)
  aggregates <- c(sum = "sum", mean = "avg", median = "median", count = "count",
                  min = "min", max = "max", variance = "var_samp", stdev = "stddev_samp",
                  distinctCount = "count")
  measure <- function(m) {
    stopifnot(is.character(m$agg), length(m$agg) == 1L, m$agg %in% names(aggregates))
    if (m$agg == "count" && m$field %in% c("*", "gw_count_fid")) {
      arg <- "*"
    } else {
      arg <- field(m$field)
      if (m$agg == "distinctCount") arg <- paste("DISTINCT", arg)
    }
    sprintf("%s(%s) AS %s", aggregates[[m$agg]], arg, identifier(m$asFieldKey))
  }

  # Each step sees only columns projected by its predecessor.
  source <- "gwalkr_mid_table"
  for (step in steps) {
    select <- "*"
    suffix <- ""
    if (identical(step$type, "view")) {
      stopifnot(length(step$query) == 1L)
      q <- step$query[[1]]
      if (identical(q$op, "raw")) {
        if (!identical(q$fields, list("*"))) {
          select <- columns(q$fields)
          fields <- unlist(q$fields)
        }
      } else {
        stopifnot(identical(q$op, "aggregate"))
        groups <- columns(q$groupBy)
        select <- c(groups, vapply(q$measures, measure, character(1)))
        fields <- c(unlist(q$groupBy), vapply(q$measures, function(m) m$asFieldKey, character(1)))
        if (length(groups)) suffix <- paste("GROUP BY", paste(groups, collapse = ", "))
      }
      stopifnot(length(select) > 0L)
    } else if (identical(step$type, "transform")) {
      stopifnot(length(step$transform) <= 16L)
      extra <- vapply(step$transform, kernel_transform, character(1),
                      field = field, identifier = identifier, bind = bind)
      select <- c("*", extra)
      fields <- c(fields, vapply(step$transform, function(t) t$key, character(1)))
    } else if (identical(step$type, "filter")) {
      terms <- vapply(step$filters, kernel_filter, character(1), field = field, bind = bind)
      if (length(terms)) suffix <- paste("WHERE", paste(terms, collapse = " AND "))
    } else {
      stopifnot(identical(step$type, "sort"), step$sort %in% c("ascending", "descending"))
      order <- if (step$sort == "ascending") "ASC" else "DESC"
      suffix <- paste("ORDER BY", paste(columns(step$by), order, collapse = ", "))
    }
    source <- sprintf("(SELECT %s FROM %s %s)", paste(select, collapse = ", "), source, suffix)
  }
  page <- function(value, default) {
    if (is.null(value)) return(default)
    stopifnot(is.numeric(value), length(value) == 1L, is.finite(value),
              value >= 0, value == floor(value))
    value
  }
  limit <- min(page(payload$limit, 50000), 50000)
  offset <- page(payload$offset, 0)
  sql <- paste("SELECT * FROM", source, "LIMIT", bind(limit), "OFFSET", bind(offset))
  dbGetQuery(con, sql, params = params)
}
