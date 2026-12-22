length == 1 and (.[0] |
  type == "object" and
  all(.addons, .extras, .images, .latest, .licenses, .packages; type == "object") and
  (.packages | length > 0) and (.latest | length > 0)
)
