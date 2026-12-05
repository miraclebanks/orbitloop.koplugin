local _ = require("gettext")
return {
    name = "orbitloop",
    fullname = _("OrbitLoop"),
    version = "1.3.0",
    description = _([[Loops your books between your KOReader library and BookOrbit, both ways: books in KOReader that BookOrbit doesn't have are uploaded, and books from a BookOrbit collection that KOReader doesn't have are downloaded. Works alongside the official BookOrbit plugin, which handles progress and highlights.]]),
}
