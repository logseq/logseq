/* Keep separate Launch Services identities while sharing the OCaml host. */
#include <caml/callback.h>

int main(int argc, char **argv) {
    caml_main(argv);
    return 0;
}
