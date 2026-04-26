CREATE FUNCTION test_like_bmh_bench(loops integer DEFAULT 200000)
RETURNS void
AS 'MODULE_PATHNAME', 'test_like_bmh_bench'
LANGUAGE C STRICT PARALLEL SAFE;
