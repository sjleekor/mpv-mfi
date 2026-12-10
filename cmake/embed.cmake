# Writes the contents of IN as a C++ raw string literal named kShaderSource.
file(READ "${IN}" CONTENT)
file(WRITE "${OUT}" "#pragma once\nstatic const char *kShaderSource = R\"MFI_MSL(${CONTENT})MFI_MSL\";\n")
