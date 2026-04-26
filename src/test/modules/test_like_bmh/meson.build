# Copyright (c) 2026, PostgreSQL Global Development Group

test_like_bmh_sources = files(
  'test_like_bmh.c',
)

if host_system == 'windows'
  test_like_bmh_sources += rc_lib_gen.process(win32ver_rc, extra_args: [
    '--NAME', 'test_like_bmh',
    '--FILEDESC', 'test_like_bmh - micro-benchmark for LIKE BMH threshold',])
endif

test_like_bmh = shared_module('test_like_bmh',
  test_like_bmh_sources,
  kwargs: pg_test_mod_args,
)
test_install_libs += test_like_bmh

test_install_data += files(
  'test_like_bmh.control',
  'test_like_bmh--1.0.sql',
)
