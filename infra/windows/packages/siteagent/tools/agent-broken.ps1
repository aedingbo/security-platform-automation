# DELIBERATELY BROKEN build, used only by the bad-package test.
# It installs cleanly (so Chocolatey reports success), then crashes as soon as it starts.
# This is the dangerous kind of bad patch: the install looks fine and only a health check catches it.
throw "SiteAgent failed to start: configuration format not recognized"
