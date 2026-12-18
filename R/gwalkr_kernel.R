utils::globalVariables(c(".rs.invokeShinyPaneViewer"))

convert_timestamps_in_df <- function(df) {
  for (colname in colnames(df)) {
    if (inherits(df[[colname]], "POSIXt")) {
      df[[colname]] <- as.numeric(as.POSIXct(df[[colname]], tz = "UTC")) * 1000
    }
  }
  return(df)
}

gwalkr_kernel <- function(data, lang, dark, rawFields, visConfig, toolbarExclude) {
  cat("GWalkR kernel mode initialized...\n")
  cat("Note: The console is unavailable while running a Shiny app. You can stop the app to use the console.\n")

  app_options <- if (exists(".rs.invokeShinyPaneViewer")) {
    c(launch.browser = .rs.invokeShinyPaneViewer)
  } else {
    list()
  }

  app <- shinyApp(
    ui = fluidPage(
      shinycssloaders::withSpinner(
        gwalkrOutput("gwalkr_kernel"),
        proxy.height="400px"
      )
    ),

    server = function(input, output, session) {
      con <- kernel_connection(data, session)
      token <- openssl::base64_encode(openssl::rand_bytes(32))
      path <- session$registerDataObj("GWALKR", NULL, function(data, req) {
        kernel_response(con, token, req)
      })

      x = list(
        rawFields = rawFields,
        i18nLang = lang,
        visSpec = visConfig,
        dark = dark,
        toolbarExclude = toolbarExclude,
        useKernel = TRUE,
        kernelToken = token,
        endpointPath = path
      )

      output$gwalkr_kernel = renderGwalkr({
        htmlwidgets::createWidget(
          name = 'gwalkr',
          x,
          package = 'GWalkR',
          width = '100%',
          height = '100%'
        )
      })
    },

    options = app_options
  )

  app
}

kernel_response <- function(con, token, req) {
  reply <- function(status, body = "{}") {
    httpResponse(status, "application/json", body, headers = list("Cache-Control" = "no-store"))
  }
  if (!identical(req$HTTP_X_GWALKR_TOKEN, token)) return(reply(403L))
  if (!identical(req$REQUEST_METHOD, "POST")) return(reply(405L))
  tryCatch({
    body <- req$rook.input$read(65537L)
    if (length(body) > 65536L) return(reply(413L))
    payload <- jsonlite::parse_json(rawToChar(body), simplifyVector = FALSE)
    result <- kernel_query(con, payload)
    reply(200L, toJSON(convert_timestamps_in_df(result), auto_unbox = TRUE))
  }, error = function(e) reply(400L))
}
