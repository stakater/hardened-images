ifdef ERLANG_MK_LOCK
dep_hex_core := git https://github.com/hexpm/hex_core d366662b7f753d3d94c0a2da402fc8e0e9fc29fd
dep_hex_core_commit := d366662b7f753d3d94c0a2da402fc8e0e9fc29fd
endif
ifdef ERLANG_MK_LOCK
dep_pkga := hex 1.0.0
dep_pkga_commit := 1.0.0
dep_pkga_checksum := @PKGA_SHA@
endif
ifdef ERLANG_MK_LOCK
dep_gitdep := git https://github.com/example/gitdep 0123456789abcdef0123456789abcdef01234567
dep_gitdep_commit := 0123456789abcdef0123456789abcdef01234567
endif
