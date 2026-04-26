# src/test/modules/test_like_bmh/Makefile

MODULE_big = test_like_bmh
OBJS = \
	$(WIN32RES) \
	test_like_bmh.o
PGFILEDESC = "test_like_bmh - micro-benchmark for LIKE BMH threshold"

EXTENSION = test_like_bmh
DATA = test_like_bmh--1.0.sql

ifdef USE_PGXS
PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
else
subdir = src/test/modules/test_like_bmh
top_builddir = ../../../..
include $(top_builddir)/src/Makefile.global
include $(top_srcdir)/contrib/contrib-global.mk
endif
