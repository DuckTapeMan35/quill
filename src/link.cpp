#include "lld/Common/Driver.h"
#include "llvm/Support/raw_ostream.h"

#include <cstring>
#include <string>

LLD_HAS_DRIVER(elf)

// LLD's ELF driver, as `ld.lld` would run it. What it says on failure goes in
// `message`, cut to fit.
extern "C" int quill_link(const char **args, size_t count, char *message,
                          size_t capacity) {
  std::string said;
  llvm::raw_string_ostream errors(said);
  lld::Result result =
      lld::lldMain(llvm::ArrayRef<const char *>(args, count), errors, errors,
                   {{lld::Gnu, &lld::elf::link}});
  errors.flush();
  size_t length = said.size() < capacity - 1 ? said.size() : capacity - 1;
  std::memcpy(message, said.data(), length);
  message[length] = 0;
  return result.retCode;
}
