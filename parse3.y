/**********************************************************************

  parse3.y - parse.y grammar producing Prism nodes

  $Author$
  created at: Fri May 28 18:02:42 JST 1993

  Copyright (C) 1993-2007 Yukihiro Matsumoto

**********************************************************************/

%{

#if !YYPURE
# error needs pure parser
#endif
#define YYDEBUG 1
#define YYERROR_VERBOSE 1
#define YYSTACK_USE_ALLOCA 0
#define YYMALLOC(size) pm_arena_alloc(p->prism->arena, (size), PRISM_ALIGNOF(max_align_t))
#define YYFREE(ptr) ((void)(ptr))

/* For Ripper */
#ifdef RUBY_EXTCONF_H
# include RUBY_EXTCONF_H
#endif

#ifndef RIPPER
#define rb_ruby_parser_mark parse3_parser_mark
#define rb_ruby_parser_free parse3_parser_free
#define rb_ruby_parser_memsize parse3_parser_memsize
#define ruby_abi_version parse3_ruby_abi_version
#else
#define rb_ruby_parser_mark ripper_parser_mark
#define rb_ruby_parser_free ripper_parser_free
#define rb_ruby_parser_memsize ripper_parser_memsize
#endif

#include "ruby/internal/config.h"
#include "internal/thread.h"

#include <errno.h>


#include "internal.h"
#include "internal/array.h"
#include "internal/bignum.h"
#include "internal/compile.h"
#include "internal/compilers.h"
#include "internal/complex.h"
#include "internal/encoding.h"
#include "internal/error.h"
#include "internal/gc.h"
#include "internal/hash.h"
#include "internal/io.h"
#include "internal/numeric.h"
#include "internal/parse.h"
#include "internal/rational.h"
#include "internal/re.h"
#include "internal/ruby_parser.h"
#include "internal/symbol.h"
#include "internal/thread.h"
#include "node.h"
#include "probes.h"
#include "regenc.h"
#include "ruby/encoding.h"
#include "ruby/regex.h"
#include "ruby/ruby.h"
#include "ruby/st.h"
#include "ruby/util.h"
#include "ruby/ractor.h"
#include "symbol.h"


#define compile_callback rb_suppress_tracing

#include "prism/prism.h"
#include "iseq.h"
#include "prism_compile.h"
#include "prism/internal/options.h"
#include "prism/internal/source.h"
#include "prism/internal/arena.h"
#include "prism/internal/integer.h"
#include "prism/internal/regexp.h"
#include "prism/internal/diagnostic.h"
#include "prism/internal/parser.h"
#include "prism/internal/line_offset_list.h"
#include "prism/internal/node.h"

/* The lexer, production order and Ripper events follow parse.y. Grammar
 * actions build Prism nodes directly; the final walks resolve local-variable
 * depths and context-dependent node flags before prism_compile.c consumes them.
 * Token locations are passed from grammar reductions, including absent optional
 * tokens. Nodes, tokens and construction lists belong to one pm_arena_t. Ripper keeps
 * its callback VALUEs separately and releases the arena after each parse. */
#undef YYLTYPE
#define YYLTYPE pm_location_t
static const YYLTYPE NULL_LOC = {0};
#define THEN_LOC(token, loc) ((token) == keyword_then ? (loc) : &NULL_LOC)

struct parse3_data;
struct def_head;
struct lex_context;
enum p3_value_kind { P3_ABSENT, P3_NODE, P3_TEXT, P3_NUMBER, P3_SEQUENCE };
struct p3_token {
    const char *bytes;
    size_t length;
    pm_location_t location;
    int kind;
    rb_encoding *encoding;
};
struct p3_sequence;
/* Heterogeneous construction values and shared factory arguments use this C
 * union. Ordinary grammar symbols carry raw Prism/token/list pointers in
 * YYSTYPE. No carrier is a Ruby object or an intermediate legacy AST. */
typedef struct {
    enum p3_value_kind kind;
    union {
        pm_node_t *node;
        struct p3_token *token;
        struct p3_sequence *sequence;
        int number;
    };
} p3_value_t;
/* Unfinished node lists use Prism's growable storage. Heterogeneous syntax
 * tuples (parameter tails and pattern components) use C values, never Ruby. */
struct p3_sequence {
    bool nodes_only;
    pm_scratch_node_list_t nodes;
    pm_node_list_t finalized;
    uint32_t size, capacity;
    p3_value_t *values;
    pm_location_t opening, closing, trailing_comma;
};
/* A Prism StatementsNode with growable storage while its grammar rule is
 * still reducing. Its body remains directly readable as a Prism node list. */
struct parse3_statements {
    pm_statements_node_t node;
    pm_scratch_node_list_t body;
    pm_location_t statement_location;
    uint32_t end_offset;
    bool trailing_semicolon;
};
/* Some parse.y semantic values have a different location from the Prism node. */
struct parse3_begin {
    pm_begin_node_t node;
    pm_location_t statement_location;
};
struct parse3_parentheses {
    pm_parentheses_node_t node;
    pm_location_t statement_location;
};
struct parse3_ensure {
    pm_ensure_node_t node;
    pm_location_t body_location;
    uint32_t end_offset;
};
struct parse3_rescue {
    pm_rescue_node_t node;
    uint32_t end_offset;
};
struct p3_regexp_literal {
    pm_string_node_t node;
#ifdef RIPPER
    /* Keep the encoding index and mode for combinations such as /un. */
    int options;
#else
    bool onig_error;
#endif
};
struct p3_string_segment { uint32_t start, end, cooked_end; };
struct p3_segment_list { struct p3_string_segment *values; uint32_t size, capacity; };
struct p3_token_list { struct p3_token **values; uint32_t size, capacity; bool unordered; };
struct pattern_table { st_table *table; struct pattern_table *next; };
struct case_labels {
    st_table *table;
    struct case_labels *prev;
};
struct p3_delimiter { pm_node_t *node; pm_location_t opening, closing; struct p3_delimiter *next; };
#define P3_NONE ((p3_value_t){0})
static inline bool p3_none_p(p3_value_t v) { return v.kind == P3_ABSENT; }
static inline bool p3_sequence_p(p3_value_t v) { return v.kind == P3_SEQUENCE; }
static inline bool p3_text_p(p3_value_t v) { return v.kind == P3_TEXT; }
static inline p3_value_t p3_number(int n) { return (p3_value_t){.kind = P3_NUMBER, .number = n}; }
static inline long p3_sequence_size(p3_value_t v) { return v.kind != P3_SEQUENCE ? 0 : v.sequence->nodes_only ? v.sequence->nodes.size : v.sequence->size; }
static inline p3_value_t p3_sequence_at(p3_value_t v, long i) {
    if (v.kind != P3_SEQUENCE) return P3_NONE;
    long size = p3_sequence_size(v);
    if (i < 0) i += size;
    if (i < 0 || i >= size) return P3_NONE;
    if (v.sequence->nodes_only) return (p3_value_t){.kind = P3_NODE, .node = v.sequence->nodes.nodes[i]};
    return v.sequence->values[i];
}
static inline const char * p3_text_ptr(p3_value_t);
static inline long p3_text_size(p3_value_t);
static inline p3_value_t p3_from_node(pm_node_t *n) { return n ? (p3_value_t){.kind=P3_NODE, .node=n} : P3_NONE; }
static inline p3_value_t p3_from_token(struct p3_token *t) { return t ? (p3_value_t){.kind=P3_TEXT, .token=t} : P3_NONE; }
static inline p3_value_t p3_from_sequence(struct p3_sequence *l) { return l ? (p3_value_t){.kind=P3_SEQUENCE, .sequence=l} : P3_NONE; }
static inline pm_node_t *p3_to_node(p3_value_t v) { RUBY_ASSERT(v.kind==P3_NODE || v.kind==P3_ABSENT); return v.kind==P3_NODE ? v.node : NULL; }
static inline struct p3_sequence *p3_to_sequence(p3_value_t v) { RUBY_ASSERT(v.kind==P3_SEQUENCE || v.kind==P3_ABSENT); return v.kind==P3_SEQUENCE ? v.sequence : NULL; }
static inline p3_value_t p3_identity(p3_value_t v) { return v; }
#define p3_semantic(v) _Generic((v), pm_node_t *: p3_from_node, struct p3_sequence *: p3_from_sequence, p3_value_t: p3_identity)(v)

static p3_value_t p3_sequence_push(struct parser_params *p, p3_value_t value, p3_value_t item);
static p3_value_t p3_sequence_unshift(struct parser_params *p, p3_value_t list, p3_value_t item);
static p3_value_t p3_sequence_concat(struct parser_params *p, p3_value_t list, p3_value_t other);
static p3_value_t p3_sequence_dup(struct parser_params *p, p3_value_t value);
static p3_value_t p3_text_new(struct parse3_data *q, const char *bytes, size_t length);
static p3_value_t p3_text_encoded(struct parse3_data *q, const char *bytes, size_t length, rb_encoding *encoding);

struct parse3_data {
    pm_arena_t *arena;
    pm_parser_t *parser;
    const pm_options_t *options;
    VALUE source, path, errors;
    struct p3_token_list tokens;
    struct p3_segment_list string_segments;
    pm_node_t *result;
    p3_value_t literal;
    struct pattern_table *pattern_tables;
    struct pattern_table *pattern_key_tables;
    struct p3_delimiter *delimiters;
    uint32_t string_segment_start;
    bool string_lexing, string_squiggly;
    bool debug;
    struct parser_params *ruby_parser;
    struct lex_pointer_string input;
};

enum cond_type {
    COND_IN_OP,
    COND_IN_COND,
    COND_IN_FF
};

static void p3_text_cat(struct parse3_data *q, p3_value_t value, const char *suffix);
static pm_node_t *p3_alloc(struct parse3_data *q, pm_node_type_t type, size_t size, pm_location_t loc);
static pm_location_t node_location(const pm_node_t *node);
static pm_location_t p3_vloc(p3_value_t value);
static pm_location_t p3_join(pm_location_t left, pm_location_t right);
static uint32_t statement_end_offset(const YYLTYPE *terms, bool semicolon);
static pm_constant_id_t p3_name(struct parse3_data *q, ID id);
static pm_constant_id_t p3_text_name(struct parse3_data *q, p3_value_t value);
static pm_node_list_t p3_list(struct parse3_data *q, p3_value_t value);
static pm_statements_node_t *p3_statements(struct parse3_data *q, p3_value_t value);
static pm_arguments_node_t *p3_args(struct parse3_data *q, p3_value_t value);
static pm_node_t *p3_reference(struct parser_params *p, ID id, int type, bool target, uint32_t depth, pm_location_t loc);
static pm_node_t *p3_multi_target(struct parse3_data *q, p3_value_t values, pm_location_t loc);
static pm_node_t *p3_write(struct parse3_data *q, pm_node_t *target, pm_node_t *value, pm_location_t loc, pm_location_t op);
static pm_call_node_t *p3_call(struct parse3_data *q, pm_node_t *receiver, ID name, p3_value_t args, pm_location_t loc);
static pm_node_t *p3_expression(struct parse3_data *q, p3_value_t value);
static pm_node_list_t p3_parameters_list(struct parse3_data *q, p3_value_t value);
static void p3_string_bounds(struct parse3_data *q, pm_node_t *node, pm_location_t *opening, pm_location_t *closing);
static void cond0(struct parser_params *p, pm_node_t *node, enum cond_type type, bool top);
static pm_node_t *p3_shareable(struct parser_params *p, pm_node_t *node, enum rb_parser_shareability shareability);
static const pm_regexp_match_t *p3_regexp(struct parser_params *p, pm_node_t *node, bool captures);
static pm_node_t *p3_match_write(struct parser_params *p, pm_call_node_t *call, const pm_regexp_match_t *match);

static rb_code_position_t source_position(struct parser_params *p, uint32_t offset);
static void print_location(struct parser_params *p, pm_location_t loc);

static inline pm_location_t
location_span(uint32_t start, uint32_t end)
{
    return (pm_location_t){start, end >= start ? end - start : 0};
}

static inline pm_location_t
optional_location(const pm_location_t *loc)
{
    return loc ? *loc : NULL_LOC;
}

#define NEW_PM_NODE(type, upper, loc)                                                                                 \
    ((pm_##type##_node_t *)p3_alloc(q, PM_##upper##_NODE, sizeof(pm_##type##_node_t), (loc)))

static void parse3_printf(struct parser_params *p, const char *fmt, ...);
static void p3_print_semantic(struct parser_params *p, p3_value_t value);
static VALUE parse3_literal_value(struct parser_params *p, const pm_node_t *node);

static pm_node_t *new_required_arg(struct parser_params *p, ID id, const YYLTYPE *location);
static pm_node_t *new_block_local(struct parser_params *p, ID id, const YYLTYPE *location);
static pm_node_t *new_label(struct parser_params *p, ID id, const YYLTYPE *location);
static pm_node_t *new_pinned_variable(struct parser_params *p, ID id, const YYLTYPE *location, const YYLTYPE *operator, const YYLTYPE *name_location);
static pm_node_t *new_vcall(struct parser_params *p, ID id, const YYLTYPE *location);
static pm_node_t *p3_new_statements(struct parser_params *p, const YYLTYPE *location);
static pm_node_t *p3_new_program(struct parser_params *p, pm_node_t *statements_value, const YYLTYPE *location);
static struct p3_sequence *new_list(struct parser_params *p, const YYLTYPE *location);
static struct p3_sequence *new_list_with_item(struct parser_params *p, pm_node_t *item);
static pm_node_t *new_block_pass(struct parser_params *p, pm_node_t *expression, const YYLTYPE *operator, const YYLTYPE *location);
static struct p3_sequence *args_add_block(struct parser_params *p, struct p3_sequence *arguments, pm_node_t *block, const YYLTYPE *location);
static struct p3_sequence *arg_paren(struct parser_params *p, p3_value_t arguments, const YYLTYPE *location, const YYLTYPE *opening_loc, const YYLTYPE *closing_loc);
static pm_call_node_t *new_fcall(struct parser_params *p, ID name_value, const YYLTYPE *location);
static pm_node_t *method_add_arg(struct parser_params *p, pm_node_t *call, struct p3_sequence *arguments_value, const YYLTYPE *location);
static int parse3_node_line(struct parser_params *p, const pm_node_t *node);
static pm_node_t *new_capture_pattern(struct parser_params *p, pm_node_t *value, pm_node_t *target, const YYLTYPE *op_loc, const YYLTYPE *loc);
static pm_node_t *new_alt_pattern(struct parser_params *p, pm_node_t *left, pm_node_t *right, const YYLTYPE *operator, const YYLTYPE *location);
static pm_node_t *new_splat(struct parser_params *p, pm_node_t *value, const YYLTYPE *location, const YYLTYPE *operator);
static pm_node_t *new_no_keywords(struct parser_params *p, const YYLTYPE *location, const YYLTYPE *operator, const YYLTYPE *keyword);
enum p3_const_ref_kind { P3_CONST_PATH_FIELD, P3_CONST_PATH_REF, P3_CONST_REF, P3_TOP_CONST_FIELD, P3_TOP_CONST_REF };
static pm_node_t *new_const_ref(struct parser_params *p, enum p3_const_ref_kind kind, pm_node_t *parent, ID name, const YYLTYPE *location, const YYLTYPE *delimiter, const YYLTYPE *name_location);
static pm_node_t *new_call(struct parser_params *p, pm_node_t *receiver, ID operator, ID name, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *operator_location, const YYLTYPE *name_location);
static pm_node_t *new_field(struct parser_params *p, pm_node_t *receiver_value, ID operator, ID name_value, const YYLTYPE *location, const YYLTYPE *operator_location, const YYLTYPE *name_location);
enum p3_aref_kind { P3_AREF, P3_AREF_FIELD };
static pm_node_t *new_aref(struct parser_params *p, enum p3_aref_kind kind, pm_node_t *receiver, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing);
static struct p3_sequence *args_add_star(struct parser_params *p, p3_value_t list_value, pm_node_t *value, const YYLTYPE *location, const YYLTYPE *operator);
static struct p3_sequence *mlhs_add_post(struct parser_params *p, struct p3_sequence *head, struct p3_sequence *post, const YYLTYPE *location);
static pm_node_t *new_mlhs_paren(struct parser_params *p, p3_value_t elements, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing);
static struct p3_sequence *new_mrhs(struct parser_params *p, struct p3_sequence *elements, const YYLTYPE *location);
static pm_node_t *new_args_forward(struct parser_params *p, const YYLTYPE *location);
static pm_node_t *new_array(struct parser_params *p, struct p3_sequence *elements_value, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing);
static pm_node_t *new_assoc(struct parser_params *p, pm_node_t *key_value, pm_node_t *value_value, const YYLTYPE *operator, const YYLTYPE *location);
static pm_node_t *new_assoc_splat(struct parser_params *p, pm_node_t *value_value, const YYLTYPE *location, const YYLTYPE *operator);
enum p3_hash_kind { P3_BARE_ASSOC_HASH, P3_HASH };
enum p3_dot2_kind { P3_DOT2, P3_DOT3 };
static pm_node_t *new_range(struct parser_params *p, enum p3_dot2_kind kind, pm_node_t *left, pm_node_t *right, const YYLTYPE *location, const YYLTYPE *operator);
static void set_args_parentheses(struct parser_params *p, pm_parameters_node_t *parameters, const YYLTYPE *opening, const YYLTYPE *closing);
static pm_node_t *new_paren(struct parser_params *p, pm_node_t *body_value, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing, bool transparent);
static pm_node_t *new_string_content(struct parser_params *p, const YYLTYPE *location);
static pm_node_t *string_append(struct parser_params *p, pm_node_t *string, pm_node_t *part_value, const YYLTYPE *location);
enum p3_string_literal_kind { P3_DYNA_SYMBOL, P3_REGEXP_LITERAL, P3_STRING_LITERAL, P3_XSTRING_LITERAL };
static pm_node_t *new_string_literal(struct parser_params *p, enum p3_string_literal_kind kind, pm_node_t *parts_value, int options, const YYLTYPE *location);
static pm_node_t *new_symbol(struct parser_params *p, ID name_value, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *name_location);
static pm_node_t *new_embexpr(struct parser_params *p, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing);
static pm_node_t *new_dvar(struct parser_params *p, pm_node_t *variable, const YYLTYPE *location, const YYLTYPE *operator);
enum p3_words_add_kind { P3_QSYMBOLS_ADD, P3_QWORDS_ADD, P3_SYMBOLS_ADD, P3_WORDS_ADD };
static struct p3_sequence *p3_word_list_append(struct parser_params *p, enum p3_words_add_kind kind, struct p3_sequence *words, pm_node_t *word, const YYLTYPE *location);
enum p3_if_kind { P3_ELSIF, P3_IF, P3_IF_MOD, P3_IFOP };
enum p3_unless_kind { P3_UNLESS, P3_UNLESS_MOD };
static pm_node_t *new_error(struct parser_params *p, const YYLTYPE *location);
static pm_node_t *new_else(struct parser_params *p, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *keyword);
enum p3_while_kind { P3_UNTIL, P3_UNTIL_MOD, P3_WHILE, P3_WHILE_MOD };
static pm_node_t *new_while(struct parser_params *p, enum p3_while_kind kind, pm_node_t *predicate_value, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *do_keyword, const YYLTYPE *end_keyword);
static pm_node_t *new_return(struct parser_params *p, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *keyword);
static pm_node_t *new_break(struct parser_params *p, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *keyword);
static pm_node_t *new_next(struct parser_params *p, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *keyword);
static pm_node_t *new_redo(struct parser_params *p, const YYLTYPE *location);
static pm_node_t *new_retry(struct parser_params *p, const YYLTYPE *location);
static pm_node_t *new_yield(struct parser_params *p, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *keyword);
static pm_node_t *new_super(struct parser_params *p, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *keyword);
static pm_node_t *new_zsuper(struct parser_params *p, const YYLTYPE *location);
static pm_node_t *new_opt_arg(struct parser_params *p, ID name, pm_node_t *value, const YYLTYPE *operator, const YYLTYPE *location, const YYLTYPE *name_location);
static pm_node_t *new_rest_arg(struct parser_params *p, ID name_value, const YYLTYPE *location, const YYLTYPE *operator, const YYLTYPE *name_location);
static pm_node_t *new_kwrest_arg(struct parser_params *p, ID name_value, const YYLTYPE *location, const YYLTYPE *operator, const YYLTYPE *name_location);
static pm_node_t *new_block_arg(struct parser_params *p, ID name_value, const YYLTYPE *location, const YYLTYPE *operator, const YYLTYPE *name_location);
static pm_node_t *new_implicit_rest(struct parser_params *p, const YYLTYPE *location);
static pm_node_t *new_block_parameters(struct parser_params *p, pm_parameters_node_t *parameters, struct p3_sequence *locals, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing);
enum p3_brace_block_kind { P3_BRACE_BLOCK, P3_DO_BLOCK };
static pm_block_node_t *new_iter(struct parser_params *p, enum p3_brace_block_kind kind, pm_node_t *parameters_value, pm_node_t *body_value, const YYLTYPE *location);
static pm_node_t *new_lambda(struct parser_params *p, pm_node_t *parameters_value, pm_lambda_node_t *node, const YYLTYPE *location, const YYLTYPE *operator);
enum p3_def_kind { P3_DEF, P3_DEFS };
static struct def_head *new_def_head(struct parser_params *p, pm_node_t *receiver, ID name, struct lex_context ctxt, const YYLTYPE *keyword, const YYLTYPE *operator_location, const YYLTYPE *name_location);
static pm_node_t *new_defn(struct parser_params *p, struct def_head *head, pm_parameters_node_t *parameters, pm_node_t *body, bool endless, const YYLTYPE *location, const YYLTYPE *ending);
static pm_node_t *new_class(struct parser_params *p, pm_node_t *name, pm_node_t *superclass, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *operator, const YYLTYPE *end_keyword);
static pm_node_t *new_module(struct parser_params *p, pm_node_t *name, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *end_keyword);
static pm_node_t *new_sclass(struct parser_params *p, pm_node_t *receiver, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *operator, const YYLTYPE *end_keyword);
static pm_node_t *new_preexe(struct parser_params *p, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing);
static pm_node_t *new_postexe(struct parser_params *p, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *opening, const YYLTYPE *closing);
static pm_node_t *new_alias(struct parser_params *p, pm_node_t *new_name, pm_node_t *old_name, const YYLTYPE *location, const YYLTYPE *keyword);
static pm_node_t *new_valias(struct parser_params *p, ID new_name, pm_node_t *old_name, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *name_location);
static pm_node_t *new_undef(struct parser_params *p, struct p3_sequence *names, const YYLTYPE *location, const YYLTYPE *keyword);
static pm_node_t *new_ensure(struct parser_params *p, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *keyword, uint32_t end_offset);
static pm_node_t *new_resbody(struct parser_params *p, struct p3_sequence *exceptions, pm_node_t *reference, pm_node_t *body, pm_node_t *subsequent, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *operator, const YYLTYPE *then_keyword);
static pm_node_t *new_rescue_mod(struct parser_params *p, pm_node_t *body, pm_node_t *rescue_body, const YYLTYPE *location, const YYLTYPE *keyword);
static pm_node_t *new_begin(struct parser_params *p, pm_node_t *body_value, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *opening, const YYLTYPE *closing);
static pm_node_t *new_match(struct parser_params *p, pm_node_t *value, pm_node_t *pattern, bool required, const YYLTYPE *location, const YYLTYPE *operator);
enum p3_when_kind { P3_IN, P3_WHEN };
static struct p3_sequence *new_case_branch(struct parser_params *p, enum p3_when_kind kind, p3_value_t conditions, pm_node_t *body, p3_value_t subsequent, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *then_keyword);
static pm_node_t *new_case(struct parser_params *p, pm_node_t *predicate, struct p3_sequence *conditions_value, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *end_keyword);
static pm_node_t *new_for(struct parser_params *p, p3_value_t index, pm_node_t *collection, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *for_keyword, const YYLTYPE *index_location, const YYLTYPE *in_keyword, const YYLTYPE *do_keyword, const YYLTYPE *end_keyword);
static pm_node_t *new_aryptn(struct parser_params *p, pm_node_t *constant, struct p3_sequence *pre, pm_node_t *rest_value, struct p3_sequence *post, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing);
static pm_node_t *new_fndptn(struct parser_params *p, pm_node_t *constant, pm_node_t *left_value, struct p3_sequence *requireds, pm_node_t *right_value, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing);
static pm_node_t *new_implicit_pattern_target(struct parser_params *p, ID id, const pm_symbol_node_t *key);
static pm_node_t *new_hshptn(struct parser_params *p, pm_node_t *constant, struct p3_sequence *elements, pm_node_t *rest_value, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing);
static p3_value_t p3_values(struct parser_params *p, size_t count, ...);
static p3_value_t parse3_scan(struct parser_params *p, int kind, p3_value_t raw);
static void parse3_heredoc_start(struct parser_params *p, rb_strterm_heredoc_t *here);
static void parse3_string_begin(struct parser_params *p);
static void parse3_string_boundary(struct parser_params *p, bool before);
static p3_value_t parse3_string(struct parser_params *p, rb_parser_string_t *string);
static pm_lambda_node_t *new_lambda_body(struct parser_params *p, pm_node_t *body, const YYLTYPE *opening_loc, const YYLTYPE *closing_loc);
static void parse3_compile_error(struct parser_params *p, const char *format, ...);
#ifndef RIPPER
static void parse3_compile_error_at(struct parser_params *p, int lineno, const rb_code_location_t *loc, VALUE message);
#endif
static void parse3_error_at(struct parser_params *p, pm_location_t location, const char *message);
static pm_node_t *p3_as_node(struct parser_params *p, p3_value_t value);

#define NEW_CASE(h, b, loc, ck_loc, ek_loc) new_case(p, h, b, loc, ck_loc, ek_loc)
#define NEW_CASE2(b, loc, ck_loc, ek_loc) new_case(p, NULL, b, loc, ck_loc, ek_loc)
#define NEW_CASE3(h, b, loc, ck_loc, ek_loc) new_case(p, h, b, loc, ck_loc, ek_loc)
#define NEW_WHILE(kind, c, b, loc, k_loc, d_loc, e_loc) new_while(p, kind, c, b, loc, k_loc, d_loc, e_loc)
#define NEW_UNTIL(kind, c, b, loc, k_loc, d_loc, e_loc) new_while(p, kind, c, b, loc, k_loc, d_loc, e_loc)
#define NEW_ITER(kind, a, b, loc) new_iter(p, kind, a, b, loc)
#define NEW_FOR(index, i, b, loc, f_loc, index_loc, i_loc, d_loc, e_loc) new_for(p, index, i, b, loc, f_loc, index_loc, i_loc, d_loc, e_loc)
#define NEW_RETRY(loc) new_retry(p, loc)
#define NEW_BEGIN(b, loc, k_loc, e_loc) new_begin(p, b, loc, k_loc, NULL, e_loc)
#define NEW_RESBODY(a, v, ex, n, loc, k_loc, o_loc, t_loc) new_resbody(p, a, v, ex, n, loc, k_loc, o_loc, t_loc)
#define NEW_ENSURE(b, loc, k_loc, end) new_ensure(p, b, loc, k_loc, end)
#define NEW_FCALL(m, loc) new_fcall(p, m, loc)
#define NEW_VCALL(m, loc) new_vcall(p, m, loc)
#define NEW_SUPER(a, loc, k_loc) new_super(p, a, loc, k_loc)
#define NEW_ZSUPER(loc) new_zsuper(p, loc)
#define NEW_RETURN(s, loc, k_loc) new_return(p, s, loc, k_loc)
#define NEW_YIELD(a, loc, k_loc) new_yield(p, a, loc, k_loc)
#define NEW_CONST(i, loc, n_loc) new_const_ref(p, P3_CONST_REF, NULL, i, loc, NULL, n_loc)
#define NEW_OPT_ARG(name, value, op_loc, loc, n_loc) new_opt_arg(p, name, value, op_loc, loc, n_loc)
#define NEW_KW_ARG(name, value, loc, n_loc) new_kw_arg(p, name, value, loc, n_loc)
#define NEW_SPLAT(a, loc, op_loc) new_splat(p, a, loc, op_loc)
#define NEW_BLOCK_PASS(b, loc, o_loc) new_block_pass(p, b, o_loc, loc)
#define NEW_DEFN(head, args, b, endless, loc, e_loc) new_defn(p, head, args, b, endless, loc, e_loc)
#define NEW_DEFS(head, args, b, endless, loc, e_loc) new_defn(p, head, args, b, endless, loc, e_loc)
#define NEW_ALIAS(n, o, loc, k_loc) new_alias(p, n, o, loc, k_loc)
#define NEW_VALIAS(n, o, loc, k_loc, n_loc) new_valias(p, n, o, loc, k_loc, n_loc)
#define NEW_UNDEF(i, loc, k_loc) new_undef(p, i, loc, k_loc)
#define NEW_CLASS(n, b, s, loc, ck_loc, io_loc, ek_loc) new_class(p, n, s, b, loc, ck_loc, io_loc, ek_loc)
#define NEW_MODULE(n, b, loc, mk_loc, ek_loc) new_module(p, n, b, loc, mk_loc, ek_loc)
#define NEW_SCLASS(r, b, loc, ck_loc, op_loc, ek_loc) new_sclass(p, r, b, loc, ck_loc, op_loc, ek_loc)
#define NEW_COLON2(kind, c, i, loc, d_loc, n_loc) new_const_ref(p, kind, c, i, loc, d_loc, n_loc)
#define NEW_COLON3(kind, i, loc, d_loc, n_loc) new_const_ref(p, kind, NULL, i, loc, d_loc, n_loc)
#define NEW_DOT2(b, e, loc, op_loc) new_range(p, P3_DOT2, b, e, loc, op_loc)
#define NEW_DOT3(b, e, loc, op_loc) new_range(p, P3_DOT3, b, e, loc, op_loc)
#define NEW_POSTEXE(b, loc, k_loc, o_loc, c_loc) new_postexe(p, b, loc, k_loc, o_loc, c_loc)
#define NEW_SYM(name, loc, o_loc, n_loc) new_symbol(p, name, loc, o_loc, n_loc)
#define NEW_ARYPTN(c, pre, r, post, loc, o_loc, c_loc) new_aryptn(p, c, pre, r, post, loc, o_loc, c_loc)
#define NEW_HSHPTN(c, kw, kwrest, loc, o_loc, c_loc) new_hshptn(p, c, kw, kwrest, loc, o_loc, c_loc)
#define NEW_FNDPTN(c, pre, a, post, loc, o_loc, c_loc) new_fndptn(p, c, pre, a, post, loc, o_loc, c_loc)
#define NEW_ERROR(loc) new_error(p, loc)
#define NEW_BREAK(s, loc, k_loc) new_break(p, s, loc, k_loc)
#define NEW_NEXT(s, loc, k_loc) new_next(p, s, loc, k_loc)
#define NEW_REDO(loc) new_redo(p, loc)

static inline int
parse_isascii(int c)
{
    return '\0' <= c && c <= '\x7f';
}

#undef ISASCII
#define ISASCII parse_isascii

static inline int
parse_isspace(int c)
{
    return c == ' ' || ('\t' <= c && c <= '\r');
}

#undef ISSPACE
#define ISSPACE parse_isspace

static inline int
parse_iscntrl(int c)
{
    return ('\0' <= c && c < ' ') || c == '\x7f';
}

#undef ISCNTRL
#define ISCNTRL(c) parse_iscntrl(c)

static inline int
parse_isupper(int c)
{
    return 'A' <= c && c <= 'Z';
}

static inline int
parse_islower(int c)
{
    return 'a' <= c && c <= 'z';
}

static inline int
parse_isalpha(int c)
{
    return parse_isupper(c) || parse_islower(c);
}

#undef ISALPHA
#define ISALPHA(c) parse_isalpha(c)

static inline int
parse_isdigit(int c)
{
    return '0' <= c && c <= '9';
}

#undef ISDIGIT
#define ISDIGIT(c) parse_isdigit(c)

static inline int
parse_isalnum(int c)
{
    return ISALPHA(c) || ISDIGIT(c);
}

#undef ISALNUM
#define ISALNUM(c) parse_isalnum(c)

static inline int
parse_isxdigit(int c)
{
    return ISDIGIT(c) || ('A' <= c && c <= 'F') || ('a' <= c && c <= 'f');
}

#undef ISXDIGIT
#define ISXDIGIT(c) parse_isxdigit(c)

#include "parser_st.h"

#undef STRCASECMP
#define STRCASECMP rb_parser_st_locale_insensitive_strcasecmp

#undef STRNCASECMP
#define STRNCASECMP rb_parser_st_locale_insensitive_strncasecmp

#ifdef RIPPER
#include "ext/ripper/ripper_init.h"
#endif

enum rescue_context {
    before_rescue,
    after_rescue,
    after_else,
    after_ensure,
};

struct lex_context {
    unsigned int in_defined: 1;
    unsigned int in_kwarg: 1;
    unsigned int in_argdef: 1;
    unsigned int in_def: 1;
    unsigned int in_class: 1;
    unsigned int has_trailing_semicolon: 1;
    BITFIELD(enum rb_parser_shareability, shareable_constant_value, 2);
    BITFIELD(enum rescue_context, in_rescue, 2);
    unsigned int cant_return: 1;
    unsigned int in_alt_pattern: 1;
    unsigned int capture_in_pattern: 1;
};
struct block_exit {
    pm_node_t *node;
    YYLTYPE location;
    struct block_exit *next;
};

struct block_exits {
    struct block_exit *head;
    struct block_exit **tail;
};

struct numparam_save {
    pm_node_t *inner;
    pm_node_t *it;
};

struct def_head {
    pm_node_t *receiver;
    ID name;
    struct lex_context ctxt;
    YYLTYPE keyword_loc, operator_loc, name_loc;
    struct block_exits *exits;
    int max_numparam;
    struct numparam_save numparam_save;
};


typedef struct RNode_DEF_TEMP rb_node_def_temp_t;

#if defined(__GNUC__) && !defined(__clang__)
// Suppress "parameter passing for argument of type 'struct
// lex_context' changed" notes.  `struct lex_context` is file scope,
// and has no ABI compatibility issue.
RBIMPL_WARNING_PUSH()
RBIMPL_WARNING_IGNORED(-Wpsabi)
RBIMPL_WARNING_POP()
// Not sure why effective even after popped.
#endif

#include "parse3.h"

#define NO_LEX_CTXT (struct lex_context){0}

#ifndef WARN_PAST_SCOPE
# define WARN_PAST_SCOPE 0
#endif

#define TAB_WIDTH 8

#define yydebug (p->debug)	/* disable the global variable definition */

#define YYFPRINTF(out, ...)	parse3_printf(p, __VA_ARGS__)
#define YY_LOCATION_PRINT(File, loc, p) print_location(p, loc)
#define YYLLOC_DEFAULT(Current, Rhs, N) do { \
    uint32_t end = PM_LOCATION_END(&YYRHSLOC(Rhs, N)); \
    (Current) = location_span((N) ? YYRHSLOC(Rhs, 1).start : end, end); \
} while (0)
#define YY_(Msgid) \
    (((Msgid)[0] == 'm') && (strcmp((Msgid), "memory exhausted") == 0) ? \
     "nesting too deep" : (Msgid))

#define RUBY_SET_YYLLOC_FROM_STRTERM_HEREDOC(Current)			\
    parse3_set_location_from_strterm_heredoc(p, &p->lex.strterm->u.heredoc, &(Current))
#define RUBY_SET_YYLLOC_OF_DELAYED_TOKEN(Current)			\
    parse3_set_location_of_delayed_token(p, &(Current))
#define RUBY_SET_YYLLOC_OF_HEREDOC_END(Current)				\
    parse3_set_location_of_heredoc_end(p, &(Current))
#define RUBY_SET_YYLLOC_OF_DUMMY_END(Current)				\
    parse3_set_location_of_dummy_end(p, &(Current))
#define RUBY_SET_YYLLOC_OF_NONE(Current)				\
    parse3_set_location_of_none(p, &(Current))
#define RUBY_SET_YYLLOC(Current)					\
    parse3_set_location(p, &(Current))
#define RUBY_INIT_YYLLOC() current_location(p, p->lex.ptok, p->lex.pcur)

/* Saturate instead of wrapping to a column before the line. */
static inline int
parser_column(rb_len_t pos)
{
#if SIZEOF_INT < SIZEOF_RB_LEN_T
    if (pos > INT_MAX) return INT_MAX;
#endif
    return (int)pos;
}

#define IS_lex_state_for(x, ls)	((x) & (ls))
#define IS_lex_state_all_for(x, ls) (((x) & (ls)) == (ls))
#define IS_lex_state(ls)	IS_lex_state_for(p->lex.state, (ls))
#define IS_lex_state_all(ls)	IS_lex_state_all_for(p->lex.state, (ls))

# define SET_LEX_STATE(ls) \
    parser_set_lex_state(p, ls, __LINE__)
static inline enum lex_state_e parser_set_lex_state(struct parser_params *p, enum lex_state_e ls, int line);

typedef VALUE stack_type;


# define SHOW_BITSTACK(stack, name) (p->debug ? parse3_show_bitstack(p, stack, name, __LINE__) : (void)0)
# define BITSTACK_PUSH(stack, n) (((p->stack) = ((p->stack)<<1)|((n)&1)), SHOW_BITSTACK(p->stack, #stack"(push)"))
# define BITSTACK_POP(stack)	 (((p->stack) = (p->stack) >> 1), SHOW_BITSTACK(p->stack, #stack"(pop)"))
# define BITSTACK_SET_P(stack)	 (SHOW_BITSTACK(p->stack, #stack), (p->stack)&1)
# define BITSTACK_SET(stack, n)	 ((p->stack)=(n), SHOW_BITSTACK(p->stack, #stack"(set)"))

/* A flag to identify keyword_do_cond, "do" keyword after condition expression.
   Examples: `while ... do`, `until ... do`, and `for ... in ... do` */
#define COND_PUSH(n)	BITSTACK_PUSH(cond_stack, (n))
#define COND_POP()	BITSTACK_POP(cond_stack)
#define COND_P()	BITSTACK_SET_P(cond_stack)
#define COND_SET(n)	BITSTACK_SET(cond_stack, (n))

/* A flag to identify keyword_do_block; "do" keyword after command_call.
   Example: `foo 1, 2 do`. */
#define CMDARG_PUSH(n)	BITSTACK_PUSH(cmdarg_stack, (n))
#define CMDARG_POP()	BITSTACK_POP(cmdarg_stack)
#define CMDARG_P()	BITSTACK_SET_P(cmdarg_stack)
#define CMDARG_SET(n)	BITSTACK_SET(cmdarg_stack, (n))

struct vtable {
    ID *tbl;
    int pos;
    int capa;
    struct vtable *prev;
};

struct local_vars {
    struct vtable *args;
    struct vtable *vars;
    struct vtable *used;
# if WARN_PAST_SCOPE
    struct vtable *past;
# endif
    struct local_vars *prev;
    struct {
        pm_node_t *outer, *inner, *current;
    } numparam;
    pm_node_t *it;
};


enum {
    ORDINAL_PARAM = -1,
    NO_PARAM = 0,
    NUMPARAM_MAX = 9,
};

#define DVARS_INHERIT ((void*)1)
#define DVARS_TOPSCOPE NULL
#define DVARS_TERMINAL_P(tbl) ((tbl) == DVARS_INHERIT || (tbl) == DVARS_TOPSCOPE)

typedef struct token_info {
    const char *token;
    rb_code_position_t beg;
    int indent;
    int nonspc;
    struct token_info *next;
} token_info;

typedef struct end_expect_token_locations {
    const rb_code_position_t *pos;
    struct end_expect_token_locations *prev;
} end_expect_token_locations_t;

typedef struct parser_string_buffer_elem {
    struct parser_string_buffer_elem *next;
    long len;  /* Total length of allocated buf */
    long used; /* Current usage of buf */
    rb_parser_string_t *buf[FLEX_ARY_LEN];
} parser_string_buffer_elem_t;

typedef struct parser_string_buffer {
    parser_string_buffer_elem_t *head;
    parser_string_buffer_elem_t *last;
} parser_string_buffer_t;

#define AFTER_HEREDOC_WITHOUT_TERMINATOR ((rb_parser_string_t *)1)

/*
    Structure of Lexer Buffer:

 lex.pbeg     lex.ptok     lex.pcur     lex.pend
    |            |            |            |
    |------------+------------+------------|
                 |<---------->|
                     token
*/
struct strterm_entry {
    rb_strterm_t term;
    uint32_t heredoc_line_offset;
    struct strterm_entry *next;
};

struct parser_params {
    YYSTYPE *lval;
    YYLTYPE *yylloc;

    struct {
        rb_strterm_t *strterm;
        rb_parser_lex_gets_func *gets;
        rb_parser_input_data input;
        parser_string_buffer_t string_buffer;
        rb_parser_string_t *lastline;
        rb_parser_string_t *nextline;
        const char *pbeg;
        uint32_t line_offset, next_line_offset;
        const char *pcur;
        const char *pend;
        const char *ptok;
        enum lex_state_e state;
        /* track the nest level of any parens "()[]{}" */
        int paren_nest;
        /* keep p->lex.paren_nest at the beginning of lambda "->" to detect tLAMBEG and keyword_do_LAMBDA */
        int lpar_beg;
        /* track the nest level of only braces "{}" */
        int brace_nest;
    } lex;
    stack_type cond_stack;
    stack_type cmdarg_stack;
    int tokidx;
    int toksiz;
    int heredoc_end;
    int heredoc_indent;
    int heredoc_line_indent;
    char *tokenbuf;
    struct local_vars *lvtbl;
    st_table *pvtbl;
    st_table *pktbl;
    int line_count;
    int ruby_sourceline;	/* current line no. */
    const char *ruby_sourcefile; /* current source file */
    VALUE ruby_sourcefile_string;
    rb_encoding *enc;
    token_info *token_info;
    struct case_labels *case_labels;
    struct block_exits *exits;

    VALUE debug_buffer;
    VALUE debug_output;

    struct {
        rb_parser_string_t *token;
        pm_location_t location;
        int beg_line;
        int beg_col;
        int end_line;
        int end_col;
    } delayed;


    st_table *warn_duplicate_keys_table;

    int max_numparam;
    ID it_id;

    struct lex_context ctxt;

    const struct rb_iseq_struct *parent_iseq;

    /* compile_option */
    signed int frozen_string_literal:2; /* -1: not specified, 0: false, 1: true */

    unsigned int command_start:1;
    unsigned int eofp: 1;
    unsigned int ruby__end__seen: 1;
    unsigned int debug: 1;
    unsigned int has_shebang: 1;
    unsigned int token_seen: 1;
    unsigned int token_info_enabled: 1;
# if WARN_PAST_SCOPE
    unsigned int past_scope_enabled: 1;
# endif
    unsigned int error_p: 1;
    unsigned int cr_seen: 1;

    /* Streaming hash state of the source bytes read so far. */
    rb_source_hash_state_t source_hash;

#if   defined(RIPPER)
    /* Ripper only */

    VALUE value;
    VALUE result;
    VALUE parsing_thread;
    VALUE s_value; /* Token VALUE */
    VALUE s_lvalue; /* VALUE generated by rule action (reduce) */
    VALUE s_value_stack;
#endif
    struct parse3_data *prism;
    struct strterm_entry *strterms;
};

#define NUMPARAM_ID_P(id) numparam_id_p(p, id)
#define NUMPARAM_ID_TO_IDX(id) (unsigned int)(((id) >> ID_SCOPE_SHIFT) - (tNUMPARAM_1 - 1))
#define NUMPARAM_IDX_TO_ID(idx) TOKEN2LOCALID((tNUMPARAM_1 - 1 + (idx)))
static int
numparam_id_p(struct parser_params *p, ID id)
{
    if (!is_local_id(id) || id < (tNUMPARAM_1 << ID_SCOPE_SHIFT)) return 0;
    unsigned int idx = NUMPARAM_ID_TO_IDX(id);
    return idx > 0 && idx <= NUMPARAM_MAX;
}
static bool numparam_name(struct parser_params *p, ID id);
static struct numparam_save numparam_push(struct parser_params *p);
static void numparam_pop(struct parser_params *p, const struct numparam_save *save);
static bool p3_empty_parameters(pm_parameters_node_t *n);
static pm_node_t *args_with_numbered(struct parser_params *p, pm_node_t *args, int max_numparam, ID it_id, const YYLTYPE *loc);

#ifdef RIPPER
static void
after_shift(struct parser_params *p)
{
    if (p->debug) {
        parse3_printf(p, "after-shift: %+"PRIsVALUE"\n", p->s_value);
    }
    rb_ary_push(p->s_value_stack, p->s_value);
    p->s_value = Qnil;
}

static void
before_reduce(int len, struct parser_params *p)
{
    // Initialize $$ with $1.
    if (len) p->s_lvalue = rb_ary_entry(p->s_value_stack, -len);
}

static void
after_reduce(int len, struct parser_params *p)
{
    for (int i = 0; i < len; i++) {
        VALUE tos = rb_ary_pop(p->s_value_stack);
        if (p->debug) {
            parse3_printf(p, "after-reduce pop: %+"PRIsVALUE"\n", tos);
        }
    }
    if (p->debug) {
        parse3_printf(p, "after-reduce push: %+"PRIsVALUE"\n", p->s_lvalue);
    }
    rb_ary_push(p->s_value_stack, p->s_lvalue);
    p->s_lvalue = Qnil;
}

static void
after_shift_error_token(struct parser_params *p)
{
    if (p->debug) {
        parse3_printf(p, "after-shift-error-token:\n");
    }
    rb_ary_push(p->s_value_stack, Qnil);
}

static void
after_pop_stack(int len, struct parser_params *p)
{
    for (int i = 0; i < len; i++) {
        VALUE tos = rb_ary_pop(p->s_value_stack);
        if (p->debug) {
            parse3_printf(p, "after-pop-stack pop: %+"PRIsVALUE"\n", tos);
        }
    }
}
#else
static void
after_shift(struct parser_params *p)
{
}

static void
before_reduce(int len, struct parser_params *p)
{
}

static void
after_reduce(int len, struct parser_params *p)
{
}

static void
after_shift_error_token(struct parser_params *p)
{
}

static void
after_pop_stack(int len, struct parser_params *p)
{
}
#endif

#define intern_cstr(n,l,en) rb_intern3(n,l,en)

#define STRING_NEW0() rb_parser_encoding_string_new(p,0,0,p->enc)

#define STR_NEW(ptr,len) rb_enc_str_new((ptr),(len),p->enc)
#define STR_NEW0() rb_enc_str_new(0,0,p->enc)
#define STR_NEW2(ptr) rb_enc_str_new((ptr),strlen(ptr),p->enc)
#define STR_NEW3(ptr,len,e,func) parser_str_new(p, (ptr),(len),(e),(func),p->enc)
#define TOK_INTERN() intern_cstr(tok(p), toklen(p), p->enc)
#define VALID_SYMNAME_P(s, l, enc, type) (rb_enc_symname_type(s, l, enc, (1U<<(type))) == (int)(type))


static st_table *
push_pvtbl(struct parser_params *p)
{
    st_table *previous = p->pvtbl;
    struct pattern_table *entry = PM_ARENA_ALLOC(p->prism->arena, struct pattern_table);
    entry->table = p->pvtbl = st_init_numtable();
    entry->next = p->prism->pattern_tables;
    p->prism->pattern_tables = entry;
    return previous;
}

static void
pop_pvtbl(struct parser_params *p, st_table *tbl)
{
    p->pvtbl = tbl;
}

static void
pop_pktbl(struct parser_params *p, st_table *tbl)
{
    if (p->pktbl) {
        struct pattern_table **entry = &p->prism->pattern_key_tables;
        while ((*entry)->table != p->pktbl) entry = &(*entry)->next;
        *entry = (*entry)->next;
        st_free_table(p->pktbl);
    }
    p->pktbl = tbl;
}

#define STRING_BUF_DEFAULT_LEN 16

static void
string_buffer_init(struct parser_params *p)
{
    parser_string_buffer_t *buf = &p->lex.string_buffer;
    const size_t size = offsetof(parser_string_buffer_elem_t, buf) + sizeof(rb_parser_string_t *) * STRING_BUF_DEFAULT_LEN;

    buf->head = buf->last = xmalloc(size);
    buf->head->len = STRING_BUF_DEFAULT_LEN;
    buf->head->used = 0;
    buf->head->next = NULL;
}

static void
string_buffer_append(struct parser_params *p, rb_parser_string_t *str)
{
    parser_string_buffer_t *buf = &p->lex.string_buffer;

    if (buf->head->used >= buf->head->len) {
        parser_string_buffer_elem_t *elem;
        long n = buf->head->len * 2;
        const size_t size = offsetof(parser_string_buffer_elem_t, buf) + sizeof(rb_parser_string_t *) * n;

        elem = xmalloc(size);
        elem->len = n;
        elem->used = 0;
        elem->next = NULL;
        buf->last->next = elem;
        buf->last = elem;
    }
    buf->last->buf[buf->last->used++] = str;
}

static void
string_buffer_free(struct parser_params *p)
{
    parser_string_buffer_elem_t *elem = p->lex.string_buffer.head;

    while (elem) {
        parser_string_buffer_elem_t *next_elem = elem->next;

        for (long i = 0; i < elem->used; i++) {
            rb_parser_string_free(p, elem->buf[i]);
        }

        xfree(elem);
        elem = next_elem;
    }
}

static inline uint32_t
cursor_offset(struct parser_params *p, const char *cursor)
{
    return p->lex.line_offset + (uint32_t)(cursor - p->lex.pbeg);
}

static inline pm_location_t
current_location(struct parser_params *p, const char *beg, const char *end)
{
    if (!p->lex.lastline) return NULL_LOC;
    return location_span(cursor_offset(p, beg), cursor_offset(p, end));
}

static rb_code_location_t
current_code_location(struct parser_params *p)
{
    return (rb_code_location_t){
        {p->ruby_sourceline, parser_column(p->lex.ptok - p->lex.pbeg)},
        {p->ruby_sourceline, parser_column(p->lex.pcur - p->lex.pbeg)}
    };
}

static void
push_end_expect_token_locations(struct parser_params *p, uint32_t start)
{
}

static void
pop_end_expect_token_locations(struct parser_params *p)
{
}

RBIMPL_ATTR_NONNULL((1, 2, 3))
static int parser_yyerror(struct parser_params *p, const YYLTYPE *yylloc, const char *msg);
RBIMPL_ATTR_NONNULL((1, 2))
static int parser_yyerror0(struct parser_params *p, const char *msg);
#define yyerror0(msg) parser_yyerror0(p, (msg))
#define yyerror1(loc, msg) parser_yyerror(p, (loc), (msg))
#define yyerror(yylloc, p, msg) parser_yyerror(p, yylloc, msg)
#define token_flush(ptr) ((ptr)->lex.ptok = (ptr)->lex.pcur)
#define lex_goto_eol(p) ((p)->lex.pcur = (p)->lex.pend)
#define lex_eol_p(p) lex_eol_n_p(p, 0)
#define lex_eol_n_p(p,n) lex_eol_ptr_n_p(p, (p)->lex.pcur, n)
#define lex_eol_ptr_p(p,ptr) lex_eol_ptr_n_p(p,ptr,0)
#define lex_eol_ptr_n_p(p,ptr,n) ((ptr)+(n) >= (p)->lex.pend)

static enum yytokentype parser_variable_name_p(const struct parser_params *p);

static void token_info_setup(struct parser_params *p, token_info *ptinfo, const char *ptr, const YYLTYPE *loc);
static void token_info_push(struct parser_params *p, const char *token, const YYLTYPE *loc);
static void token_info_pop(struct parser_params *p, const char *token, const YYLTYPE *loc);
static void token_info_warn(struct parser_params *p, const char *token, token_info *ptinfo_beg, int same, const YYLTYPE *loc);
static void token_info_drop(struct parser_params *p, const char *token, uint32_t start);

#ifdef RIPPER
#define compile_for_eval	(0)
#else
#define compile_for_eval	(p->parent_iseq != 0)
#endif

#define token_column		((int)(p->lex.ptok - p->lex.pbeg))

#define CALL_Q_P(q) ((q) == tANDDOT)

#define lambda_beginning_p() (p->lex.lpar_beg == p->lex.paren_nest)

static enum yytokentype yylex(YYSTYPE *lval, YYLTYPE *yylloc, struct parser_params *p);


static void
anddot_multiple_assignment_check(struct parser_params* p, const YYLTYPE *loc, ID id)
{
    if (id == tANDDOT) {
        yyerror1(loc, "&. inside multiple assignment destination");
    }
}

static void
set_begin_end(pm_begin_node_t *begin, pm_location_t end)
{
    begin->end_keyword_loc = end;
    if (begin->ensure_clause) {
        begin->ensure_clause->end_keyword_loc = end;
        begin->ensure_clause->base.location = p3_join(begin->ensure_clause->ensure_keyword_loc, end);
    }
    if (begin->else_clause) {
        pm_location_t else_end = begin->ensure_clause ? begin->ensure_clause->ensure_keyword_loc : end;
        begin->else_clause->end_keyword_loc = else_end;
        begin->else_clause->base.location = p3_join(begin->else_clause->else_keyword_loc, else_end);
    }
}

static void
set_body_end(pm_node_t *body, pm_location_t scope, pm_location_t end)
{
    if (!body || body->type != PM_BEGIN_NODE)
        return;
    pm_begin_node_t *begin = (pm_begin_node_t *)body;
    if (begin->begin_keyword_loc.length)
        return;
    begin->base.location = scope;
    set_begin_end(begin, end);
}

static void
set_embraced_location(struct parser_params *p, pm_block_node_t *node, const YYLTYPE *beg, const YYLTYPE *end)
{
    node->opening_loc = *beg;
    node->closing_loc = *end;
    node->base.location = p3_join(node->opening_loc, node->closing_loc);
    if (node->parameters &&
        (node->parameters->type == PM_NUMBERED_PARAMETERS_NODE || node->parameters->type == PM_IT_PARAMETERS_NODE))
        node->parameters->location = node->base.location;
    set_body_end(node->body, node->base.location, node->closing_loc);
}


static pm_node_t *
last_expr_node(pm_node_t *expr)
{
    while (expr) {
        if (expr->type == PM_STATEMENTS_NODE && ((pm_statements_node_t *)expr)->body.size) {
            pm_node_list_t *body = &((pm_statements_node_t *)expr)->body;
            expr = body->nodes[body->size - 1];
        }
        else if (expr->type == PM_PARENTHESES_NODE && ((pm_parentheses_node_t *)expr)->body) {
            expr = ((pm_parentheses_node_t *)expr)->body;
        }
        else if (expr->type == PM_BEGIN_NODE && ((pm_begin_node_t *)expr)->statements &&
                 !((pm_begin_node_t *)expr)->rescue_clause && !((pm_begin_node_t *)expr)->ensure_clause) {
            expr = &((pm_begin_node_t *)expr)->statements->base;
        }
        else {
            break;
        }
    }
    return expr;
}

static bool
literal_array_p(const pm_array_node_t *array)
{
    /* Match parse.y's LIST/ZLIST representation, not static-literal flags. */
    const pm_node_list_t *elements = &array->elements;
    if (elements->size && elements->nodes[0]->type == PM_SPLAT_NODE) {
        /* A lone splat stays SPLAT; a following keyword hash uses arg_append,
         * not last_arg_append, so it cannot fold the leading splat either. */
        if (elements->size == 1 || elements->nodes[1]->type == PM_KEYWORD_HASH_NODE) return false;
    }
    for (uint32_t i = 0; i < elements->size; i++) {
        if (elements->nodes[i]->type == PM_SPLAT_NODE) {
            const pm_node_t *value = ((const pm_splat_node_t *)elements->nodes[i])->expression;
            if (!value || value->type != PM_ARRAY_NODE) return false;
            const pm_array_node_t *operand = (const pm_array_node_t *)value;
            if (!operand->elements.size || !literal_array_p(operand)) return false;
        }
    }
    return true;
}


#ifndef RIPPER
#define yyparse parse3_yyparse
#endif


static pm_node_t *cond(struct parser_params *p, pm_node_t *node);
static pm_node_t *method_cond(struct parser_params *p, pm_node_t *node);
static void p3_conditional_end(pm_node_t *node, pm_location_t end);
static pm_node_t *new_if(struct parser_params *p, enum p3_if_kind kind, pm_node_t *predicate_value, pm_node_t *body, pm_node_t *tail, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *then_keyword, const YYLTYPE *end_keyword);
static pm_node_t *new_unless(struct parser_params *p, enum p3_unless_kind kind, pm_node_t *predicate_value, pm_node_t *body, pm_node_t *tail, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *then_keyword, const YYLTYPE *end_keyword);
static pm_node_t *logop(struct parser_params *p, ID id, pm_node_t *left, pm_node_t *right, const YYLTYPE *op_loc, const YYLTYPE *loc);

static int value_expr(struct parser_params *p, pm_node_t *node);
static void void_expr(struct parser_params *p, pm_node_t *node);
static pm_node_t *void_stmts(struct parser_params *p, pm_node_t *node);
static void block_dup_check(struct parser_params *p, pm_node_t *call, pm_block_node_t *block);

static pm_node_t *newline_node(pm_node_t *node);
static pm_node_t *block_append(struct parser_params *p, pm_node_t *statements, pm_node_t *statement, bool first, bool preceding_semicolon);
static struct p3_sequence *list_append(struct parser_params *p, struct p3_sequence *list, p3_value_t item, const YYLTYPE *location);
static pm_node_t *literal_concat(struct parser_params *p, pm_node_t *left, pm_node_t *right, const YYLTYPE *location);

static pm_node_t *call_bin_op(struct parser_params *p, pm_node_t *recv, ID id, pm_node_t *arg1, const YYLTYPE *op_loc, const YYLTYPE *loc);
static pm_node_t *call_uni_op(struct parser_params *p, ID operator, pm_node_t *value, const YYLTYPE *location, const YYLTYPE *operator_loc, const YYLTYPE *opening, const YYLTYPE *closing);
static pm_node_t *new_command_qcall(struct parser_params *p, ID atype, pm_node_t *recv, ID mid, struct p3_sequence *args, pm_block_node_t *block, const YYLTYPE *op_loc, const YYLTYPE *loc, const YYLTYPE *call_op_loc);
static pm_node_t *method_add_block(struct parser_params *p, pm_node_t *call, pm_block_node_t *block, const YYLTYPE *location);
static pm_node_t *command_add_block(struct parser_params *p, pm_node_t *call, pm_block_node_t *block, const YYLTYPE *location);

static pm_parameters_node_t *new_args(struct parser_params *, struct p3_sequence *, struct p3_sequence *, pm_node_t *, struct p3_sequence *, pm_parameters_node_t *, const YYLTYPE *);
static pm_parameters_node_t *new_args_tail(struct parser_params *p, struct p3_sequence *keywords, pm_node_t *kwrest, pm_node_t *block, const YYLTYPE *location);
static pm_node_t *new_kw_arg(struct parser_params *p, ID name, pm_node_t *value, const YYLTYPE *location, const YYLTYPE *name_location);
static void check_literal_when(struct parser_params *p, pm_node_t *arg, const YYLTYPE *loc);

static struct p3_sequence *ret_args(struct parser_params *p, struct p3_sequence *arguments);
static pm_node_t *negate_lit(struct parser_params *p, pm_node_t *node, const YYLTYPE *loc);

static pm_node_t *gettable(struct parser_params *p, ID id, const YYLTYPE *location);
static pm_node_t *assignable(struct parser_params *p, ID id, const YYLTYPE *location);

static VALUE parse3_backref_error(struct parser_params *p, pm_node_t *node);
static pm_node_t *node_assign(struct parser_params *p, p3_value_t lhs, p3_value_t rhs, enum rb_parser_shareability shareability, const YYLTYPE *location, const YYLTYPE *operator);

static pm_node_t *new_op_assign(struct parser_params *p, pm_node_t *lhs, ID operator_value, pm_node_t *rhs, enum rb_parser_shareability shareability, const YYLTYPE *location, const YYLTYPE *operator_location);
static void aryset_check(struct parser_params *p, pm_arguments_node_t *args, const YYLTYPE *loc);
static pm_node_t *new_ary_op_assign(struct parser_params *p, pm_node_t *ary, struct p3_sequence *args, ID op, pm_node_t *rhs, const YYLTYPE *loc, const YYLTYPE *opening_loc, const YYLTYPE *closing_loc, const YYLTYPE *binary_operator_loc);
static pm_node_t *new_attr_op_assign(struct parser_params *p, pm_node_t *lhs, ID atype, ID attr, ID op, pm_node_t *rhs, const YYLTYPE *loc, const YYLTYPE *call_operator_loc, const YYLTYPE *message_loc, const YYLTYPE *binary_operator_loc);
static pm_node_t *new_bodystmt(struct parser_params *p, pm_node_t *body, pm_node_t *rescue_value, pm_node_t *otherwise_value, pm_node_t *ensure, const YYLTYPE *location, const YYLTYPE *else_keyword);

static pm_node_t *const_decl(struct parser_params *p, pm_node_t *node, const YYLTYPE *location);

static pm_node_t *new_hash(struct parser_params *p, enum p3_hash_kind kind, struct p3_sequence *elements, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing);

static pm_node_t *new_defined(struct parser_params *p, pm_node_t *value, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *opening, const YYLTYPE *closing);

static pm_node_t *match_op(struct parser_params *p, pm_node_t *node1, pm_node_t *node2, const YYLTYPE *op_loc, const YYLTYPE *loc);

static void reg_fragment_setenc(struct parser_params* p, rb_parser_string_t *str, int options);

static pm_node_t *heredoc_dedent(struct parser_params *p, pm_node_t *string, int indent, const YYLTYPE *location);


#ifdef RIPPER
#define get_value(idx) (rb_ary_entry(p->s_value_stack, idx))
#define set_value(val) (p->s_lvalue = val)
static VALUE assign_error(struct parser_params *p, const char *mesg, VALUE a);
static int id_is_var(struct parser_params *p, ID id);
#endif

RUBY_SYMBOL_EXPORT_BEGIN
VALUE rb_parser_reg_compile_at(VALUE str, int options, const char *sourcefile, int sourceline);
int rb_reg_fragment_setenc(struct parser_params*, rb_parser_string_t *, int);
static enum lex_state_e parse3_trace_lex_state(struct parser_params *, enum lex_state_e, enum lex_state_e, int);
static VALUE parse3_lex_state_name(struct parser_params *p, enum lex_state_e state);
static void parse3_show_bitstack(struct parser_params *, stack_type, const char *, int);
PRINTF_ARGS(static void parse3_fatal(struct parser_params *p, const char *fmt, ...), 2, 3);
static YYLTYPE *parse3_set_location_from_strterm_heredoc(struct parser_params *p, rb_strterm_heredoc_t *here, YYLTYPE *yylloc);
static YYLTYPE *parse3_set_location_of_delayed_token(struct parser_params *p, YYLTYPE *yylloc);
static YYLTYPE *parse3_set_location_of_heredoc_end(struct parser_params *p, YYLTYPE *yylloc);
static YYLTYPE *parse3_set_location_of_dummy_end(struct parser_params *p, YYLTYPE *yylloc);
static YYLTYPE *parse3_set_location_of_none(struct parser_params *p, YYLTYPE *yylloc);
static YYLTYPE *parse3_set_location(struct parser_params *p, YYLTYPE *yylloc);
void ruby_show_error_line(struct parser_params *p, VALUE errbuf, const rb_code_location_t *yylloc, int lineno, rb_parser_string_t *str);
RUBY_SYMBOL_EXPORT_END

static void flush_string_content(struct parser_params *p, rb_encoding *enc, size_t back);
static void error_duplicate_pattern_variable(struct parser_params *p, ID id, const YYLTYPE *loc);
static int pattern_has_capture(struct parser_params *p, pm_node_t *node);
static VALUE pattern_key_string(struct parser_params *p, pm_node_t *node);
static void error_duplicate_pattern_key(struct parser_params *p, ID key, const YYLTYPE *loc);
static VALUE formal_argument_error(struct parser_params *p, ID id);
static ID shadowing_lvar(struct parser_params *p, ID name);
static void new_bv(struct parser_params *p, ID name);

static void local_push(struct parser_params*,int);
static void local_pop(struct parser_params *p);
static void local_var(struct parser_params *p, ID id);
static void arg_var(struct parser_params *p, ID id);
static int  local_id(struct parser_params *p, ID id);
static int  local_id_ref(struct parser_params *p, ID id, ID **vidrefp);
#define internal_id rb_parser_internal_id
ID internal_id(struct parser_params*);
static int check_forwarding_args(struct parser_params *p);
static void add_forwarding_args(struct parser_params *p);
static void forwarding_arg_check(struct parser_params *p, ID arg, ID all, const char *var);

static const struct vtable *dyna_push(struct parser_params *p);
static void dyna_pop(struct parser_params *p, const struct vtable *lvargs);
static int dyna_in_block(struct parser_params *p);
#define dyna_var(p, id) local_var(p, id)
static int dvar_defined(struct parser_params *p, ID id);
static int dvar_defined_ref(struct parser_params *p, ID id, ID **vidrefp, uint32_t *depth);
static int dvar_curr(struct parser_params *p, ID id);

static int lvar_defined(struct parser_params *p, ID id);


#define METHOD_NOT '!'

#define idFWD_REST   '*'
#define idFWD_KWREST idPow /* Use simple "**", as tDSTAR is "**arg" */
#define idFWD_BLOCK  '&'
#define idFWD_ALL    idDot3
#define arg_FWD_BLOCK idFWD_BLOCK

#define RE_ONIG_OPTION_IGNORECASE 1
#define RE_ONIG_OPTION_EXTEND     (RE_ONIG_OPTION_IGNORECASE<<1)
#define RE_ONIG_OPTION_MULTILINE  (RE_ONIG_OPTION_EXTEND<<1)
#define RE_OPTION_ONCE (1<<16)
#define RE_OPTION_ENCODING_SHIFT 8
#define RE_OPTION_ENCODING(e) (((e)&0xff)<<RE_OPTION_ENCODING_SHIFT)
#define RE_OPTION_ENCODING_IDX(o) (((o)>>RE_OPTION_ENCODING_SHIFT)&0xff)
#define RE_OPTION_ENCODING_NONE(o) ((o)&RE_OPTION_ARG_ENCODING_NONE)
#define RE_OPTION_MASK  0xff
#define RE_OPTION_ARG_ENCODING_NONE 32

#define CHECK_LITERAL_WHEN (st_table *)1
#define CASE_LABELS_ENABLED_P(case_labels) (case_labels && case_labels != CHECK_LITERAL_WHEN)

static struct case_labels *
push_case_labels(struct parser_params *p, st_table *table)
{
    struct case_labels *labels = PM_ARENA_ALLOC(p->prism->arena, struct case_labels);
    labels->table = table;
    labels->prev = p->case_labels;
    return p->case_labels = labels;
}

static void
pop_case_labels(struct parser_params *p, struct case_labels *labels)
{
    RUBY_ASSERT(p->case_labels == labels);
    if (CASE_LABELS_ENABLED_P(labels->table)) st_free_table(labels->table);
    p->case_labels = labels->prev;
}

static void
clear_case_labels(struct parser_params *p)
{
    /* A callback can leave yyparse without running the labels destructors. */
    while (p->case_labels) pop_case_labels(p, p->case_labels);
}

#define yytnamerr(yyres, yystr) (YYSIZE_T)rb_yytnamerr(p, yyres, yystr)
RUBY_FUNC_EXPORTED size_t rb_yytnamerr(struct parser_params *p, char *yyres, const char *yystr);

#define TOKEN2ID(tok) ( \
    tTOKEN_LOCAL_BEGIN<(tok)&&(tok)<tTOKEN_LOCAL_END ? TOKEN2LOCALID(tok) : \
    tTOKEN_INSTANCE_BEGIN<(tok)&&(tok)<tTOKEN_INSTANCE_END ? TOKEN2INSTANCEID(tok) : \
    tTOKEN_GLOBAL_BEGIN<(tok)&&(tok)<tTOKEN_GLOBAL_END ? TOKEN2GLOBALID(tok) : \
    tTOKEN_CONST_BEGIN<(tok)&&(tok)<tTOKEN_CONST_END ? TOKEN2CONSTID(tok) : \
    tTOKEN_CLASS_BEGIN<(tok)&&(tok)<tTOKEN_CLASS_END ? TOKEN2CLASSID(tok) : \
    tTOKEN_ATTRSET_BEGIN<(tok)&&(tok)<tTOKEN_ATTRSET_END ? TOKEN2ATTRSETID(tok) : \
    ((tok) / ((tok)<tPRESERVED_ID_END && ((tok)>=128 || rb_ispunct(tok)))))

static p3_value_t
p3_pattern_prepend(struct parser_params *p, p3_value_t pre_arg, p3_value_t pre_args)
{
    if (!p3_none_p(pre_arg)) {
        if (!p3_none_p(pre_args)) {
            p3_sequence_unshift(p, pre_args, pre_arg);
        }
        else {
            pre_args = p3_values(p, 1, pre_arg);
        }
    }
    return pre_args;
}


/****** Ripper *******/

#ifdef RIPPER

#include "eventids1.h"
#include "eventids2.h"

extern const struct ripper_parser_ids ripper_parser_ids;
extern const ID id_assoc;
#define ERR_MESG() STR_NEW2(mesg)


static VALUE ripper_dispatch0(struct parser_params *p, ID mid);
static VALUE ripper_dispatch1(struct parser_params *p, ID mid, VALUE a);
static VALUE ripper_dispatch2(struct parser_params *p, ID mid, VALUE a, VALUE b);
static VALUE ripper_dispatch3(struct parser_params *p, ID mid, VALUE a, VALUE b, VALUE c);
static VALUE ripper_dispatch4(struct parser_params *p, ID mid, VALUE a, VALUE b, VALUE c, VALUE d);
static VALUE ripper_dispatch5(struct parser_params *p, ID mid, VALUE a, VALUE b, VALUE c, VALUE d, VALUE e);
static VALUE ripper_dispatch7(struct parser_params *p, ID mid, VALUE a, VALUE b, VALUE c, VALUE d, VALUE e, VALUE f, VALUE g);
void ripper_error(struct parser_params *p);

#define dispatch0(n)            ripper_dispatch0(p, RIPPER_ID(n))
#define dispatch1(n,a)          ripper_dispatch1(p, RIPPER_ID(n), (a))
#define dispatch2(n,a,b)        ripper_dispatch2(p, RIPPER_ID(n), (a), (b))
#define dispatch3(n,a,b,c)      ripper_dispatch3(p, RIPPER_ID(n), (a), (b), (c))
#define dispatch4(n,a,b,c,d)    ripper_dispatch4(p, RIPPER_ID(n), (a), (b), (c), (d))
#define dispatch5(n,a,b,c,d,e)  ripper_dispatch5(p, RIPPER_ID(n), (a), (b), (c), (d), (e))
#define dispatch7(n,a,b,c,d,e,f,g) ripper_dispatch7(p, RIPPER_ID(n), (a), (b), (c), (d), (e), (f), (g))

#define yyparse ripper_yyparse

static VALUE
aryptn_pre_args(struct parser_params *p, VALUE pre_arg, VALUE pre_args)
{
    if (!NIL_P(pre_arg)) {
        if (!NIL_P(pre_args)) {
            rb_ary_unshift(pre_args, pre_arg);
        }
        else {
            pre_args = rb_ary_new_from_args(1, pre_arg);
        }
    }
    return pre_args;
}

#define ID2VAL(id) STATIC_ID2SYM(id)
#define TOKEN2VAL(t) ID2VAL(TOKEN2ID(t))
#endif /* RIPPER */

#define KWD2EID(t, v) keyword_##t


static pm_node_t *
add_block_exit(struct parser_params *p, pm_node_t *node, const YYLTYPE *loc)
{
    struct block_exits *exits = p->exits;
    if (exits && !p->ctxt.in_defined) {
        struct block_exit *exit = PM_ARENA_ALLOC(p->prism->arena, struct block_exit);
        *exit = (struct block_exit){node, *loc, 0};
        *exits->tail = exit;
        exits->tail = &exit->next;
    }
    return node;
}

static struct block_exits *
init_block_exit(struct parser_params *p)
{
    struct block_exits *old = p->exits;
    struct block_exits *exits = PM_ARENA_ALLOC(p->prism->arena, struct block_exits);
    exits->head = 0;
    exits->tail = &exits->head;
    p->exits = exits;
    return old;
}

static struct block_exits *
allow_block_exit(struct parser_params *p)
{
    struct block_exits *exits = p->exits;
    p->exits = 0;
    return exits;
}

static void
restore_block_exit(struct parser_params *p, struct block_exits *exits)
{
    p->exits = exits;
}

static void
exit_error(struct parser_params *p, const YYLTYPE *loc, const char *message)
{
#ifdef RIPPER
    yyerror1(loc, message);
#else
    /* Collect this error without skipping checks after yyparse. */
    bool error_p = p->error_p;
    parse3_error_at(p, *loc, message);
    p->error_p = error_p;
#endif
}

static void
clear_block_exit(struct parser_params *p, bool error)
{
    struct block_exits *exits = p->exits;
    if (!exits) return;
    if (error) {
        for (struct block_exit *e = exits->head; e; e = e->next) {
            const char *message;
            switch (e->node->type) {
              case PM_BREAK_NODE:
                message = "Invalid break";
                break;
              case PM_NEXT_NODE:
                message = "Invalid next";
                break;
              case PM_REDO_NODE:
                message = "Invalid redo";
                break;
              default:
                message = "unexpected node";
                break;
            }
#ifdef RIPPER
            const YYLTYPE *location = &e->location;
#else
            const YYLTYPE *location = &e->node->location;
#endif
            exit_error(p, location, message);
        }
    }
    exits->head = 0;
    exits->tail = &exits->head;
}

static void
next_rescue_context(struct lex_context *next, const struct lex_context *outer, enum rescue_context def)
{
    next->in_rescue = outer->in_rescue == after_rescue ? after_rescue : def;
}

static void
restore_defun(struct parser_params *p, struct def_head *head)
{
    /* See: def_name action */
    struct lex_context ctxt = head->ctxt;
    p->ctxt.in_def = ctxt.in_def;
    p->ctxt.shareable_constant_value = ctxt.shareable_constant_value;
    p->ctxt.in_rescue = ctxt.in_rescue;
    p->ctxt.cant_return = ctxt.cant_return;
    p->max_numparam = head->max_numparam;
    numparam_pop(p, &head->numparam_save);
    clear_block_exit(p, true);
    restore_block_exit(p, head->exits);
}

static void
endless_method_name(struct parser_params *p, ID mid, const YYLTYPE *loc)
{
    if (is_attrset_id(mid)) {
        yyerror1(loc, "setter method cannot be defined in an endless method definition");
    }
    token_info_drop(p, "def", loc->start);
}

#define debug_token_line(p, name, line) do { \
        if (p->debug) { \
            const char *const pcur = p->lex.pcur; \
            const char *const ptok = p->lex.ptok; \
            parse3_printf(p, name ":%d (%d: %"PRIdPTRDIFF"|%"PRIdPTRDIFF"|%"PRIdPTRDIFF")\n", \
                             line, p->ruby_sourceline, \
                             ptok - p->lex.pbeg, pcur - ptok, p->lex.pend - pcur); \
        } \
    } while (0)

#define begin_definition(k, loc_beg, loc_end) \
    do { \
        if (!(p->ctxt.in_class = (k)[0] != 0)) { \
            /* singleton class */ \
            p->ctxt.cant_return = !p->ctxt.in_def; \
            p->ctxt.in_def = 0; \
        } \
        else if (p->ctxt.in_def) { \
            YYLTYPE loc = location_span((loc_beg)->start, PM_LOCATION_END(loc_end)); \
            yyerror1(&loc, k " definition in method body"); \
        } \
        else { \
            p->ctxt.cant_return = 1; \
        } \
        local_push(p, 0); \
    } while (0)

#ifdef RIPPER
# define ifndef_ripper(x)
# define ifdef_ripper(r,x) (r)
#else
# define ifndef_ripper(x) x
# define ifdef_ripper(r,x) (x)
#endif

# define rb_warn0(fmt)         WARN_CALL(WARN_ARGS(fmt, 1))
# define rb_warn1(fmt,a)       WARN_CALL(WARN_ARGS(fmt, 2), (a))
# define rb_warn2(fmt,a,b)     WARN_CALL(WARN_ARGS(fmt, 3), (a), (b))
# define rb_warn3(fmt,a,b,c)   WARN_CALL(WARN_ARGS(fmt, 4), (a), (b), (c))
# define rb_warn4(fmt,a,b,c,d) WARN_CALL(WARN_ARGS(fmt, 5), (a), (b), (c), (d))
# define rb_warning0(fmt)         WARNING_CALL(WARNING_ARGS(fmt, 1))
# define rb_warning1(fmt,a)       WARNING_CALL(WARNING_ARGS(fmt, 2), (a))
# define rb_warning2(fmt,a,b)     WARNING_CALL(WARNING_ARGS(fmt, 3), (a), (b))
# define rb_warning3(fmt,a,b,c)   WARNING_CALL(WARNING_ARGS(fmt, 4), (a), (b), (c))
# define rb_warning4(fmt,a,b,c,d) WARNING_CALL(WARNING_ARGS(fmt, 5), (a), (b), (c), (d))
# define rb_warn0L(l,fmt)         WARN_CALL(WARN_ARGS_L(l, fmt, 1))
# define rb_warn1L(l,fmt,a)       WARN_CALL(WARN_ARGS_L(l, fmt, 2), (a))
# define rb_warn2L(l,fmt,a,b)     WARN_CALL(WARN_ARGS_L(l, fmt, 3), (a), (b))
# define rb_warn3L(l,fmt,a,b,c)   WARN_CALL(WARN_ARGS_L(l, fmt, 4), (a), (b), (c))
# define rb_warn4L(l,fmt,a,b,c,d) WARN_CALL(WARN_ARGS_L(l, fmt, 5), (a), (b), (c), (d))
# define rb_warning0L(l,fmt)         WARNING_CALL(WARNING_ARGS_L(l, fmt, 1))
# define rb_warning1L(l,fmt,a)       WARNING_CALL(WARNING_ARGS_L(l, fmt, 2), (a))
# define rb_warning2L(l,fmt,a,b)     WARNING_CALL(WARNING_ARGS_L(l, fmt, 3), (a), (b))
# define rb_warning3L(l,fmt,a,b,c)   WARNING_CALL(WARNING_ARGS_L(l, fmt, 4), (a), (b), (c))
# define rb_warning4L(l,fmt,a,b,c,d) WARNING_CALL(WARNING_ARGS_L(l, fmt, 5), (a), (b), (c), (d))
#ifdef RIPPER
extern const ID id_warn, id_warning, id_gets, id_assoc;
# define ERR_MESG() STR_NEW2(mesg) /* to bypass Ripper DSL */
# define WARN_S_L(s,l) STR_NEW(s,l)
# define WARN_S(s) STR_NEW2(s)
# define WARN_I(i) INT2NUM(i)
# define WARN_ID(i) rb_id2str(i)
# define PRIsWARN PRIsVALUE
# define WARN_ARGS(fmt,n) p->value, id_warn, n, rb_usascii_str_new_lit(fmt)
# define WARN_ARGS_L(l,fmt,n) WARN_ARGS(fmt,n)
# define WARN_CALL(...) rb_funcall(__VA_ARGS__)
# define WARNING_ARGS(fmt,n) p->value, id_warning, n, rb_usascii_str_new_lit(fmt)
# define WARNING_ARGS_L(l, fmt,n) WARNING_ARGS(fmt,n)
# define WARNING_CALL(...) rb_funcall(__VA_ARGS__)
#else
# define WARN_S_L(s,l) s
# define WARN_S(s) s
# define WARN_I(i) i
# define WARN_ID(i) rb_id2name(i)
# define PRIsWARN PRIsVALUE
# define WARN_ARGS(fmt,n) WARN_ARGS_L(p->ruby_sourceline,fmt,n)
# define WARN_ARGS_L(l,fmt,n) p->ruby_sourcefile, (l), (fmt)
# define WARN_CALL rb_compile_warn
# define WARNING_ARGS(fmt,n) WARN_ARGS(fmt,n)
# define WARNING_ARGS_L(l,fmt,n) WARN_ARGS_L(l,fmt,n)
# define WARNING_CALL rb_compile_warning
#endif
# define compile_error parse3_compile_error


#define WARN_EOL(tok) \
    (looking_at_eol_p(p) ? \
     (void)rb_warning0("'" tok "' at the end of line without an expression") : \
     (void)0)
static int looking_at_eol_p(struct parser_params *p);


static st_index_t
djb2(const uint8_t *str, size_t len)
{
    st_index_t hash = 5381;

    for (size_t i = 0; i < len; i++) {
        hash = ((hash << 5) + hash) + str[i];
    }

    return hash;
}

static st_index_t
parser_memhash(const void *ptr, rb_len_t len)
{
    return djb2(ptr, len);
}

#define PARSER_STRING_PTR(str) (str->ptr)
#define PARSER_STRING_LEN(str) (str->len)
#define PARSER_STRING_END(str) (&str->ptr[str->len])
#define STRING_SIZE(str) ((size_t)str->len + 1)
#define STRING_TERM_LEN(str) (1)
#define STRING_TERM_FILL(str) (str->ptr[str->len] = '\0')
#define PARSER_STRING_RESIZE_CAPA_TERM(p,str,capacity,termlen) do {\
    REALLOC_N(str->ptr, char, (size_t)total + termlen); \
    str->len = total; \
} while (0)
#define STRING_SET_LEN(str, n) do { \
    (str)->len = (n); \
} while (0)
#define PARSER_STRING_GETMEM(str, ptrvar, lenvar) \
    ((ptrvar) = str->ptr,                            \
     (lenvar) = str->len)

static inline int
parser_string_char_at_end(struct parser_params *p, rb_parser_string_t *str, int when_empty)
{
    return PARSER_STRING_LEN(str) > 0 ? (unsigned char)PARSER_STRING_END(str)[-1] : when_empty;
}

static rb_parser_string_t *
rb_parser_string_new(rb_parser_t *p, const char *ptr, rb_len_t len)
{
    rb_parser_string_t *str;

    if (len < 0) {
        rb_bug("negative string size (or size too big): %"PRIdLEN, len);
    }

    str = xcalloc(1, sizeof(rb_parser_string_t));
    str->ptr = xcalloc(len + 1, sizeof(char));

    if (ptr) {
        memcpy(PARSER_STRING_PTR(str), ptr, len);
    }
    STRING_SET_LEN(str, len);
    STRING_TERM_FILL(str);
    return str;
}

static rb_parser_string_t *
rb_parser_encoding_string_new(rb_parser_t *p, const char *ptr, rb_len_t len, rb_encoding *enc)
{
    rb_parser_string_t *str = rb_parser_string_new(p, ptr, len);
    str->coderange = RB_PARSER_ENC_CODERANGE_UNKNOWN;
    str->enc = enc;
    return str;
}


static size_t
rb_parser_str_capacity(rb_parser_string_t *str, const int termlen)
{
    return PARSER_STRING_LEN(str);
}


static void
rb_parser_string_set_encoding(rb_parser_string_t *str, rb_encoding *enc)
{
    str->enc = enc;
}

static rb_encoding *
rb_parser_str_get_encoding(rb_parser_string_t *str)
{
    return str->enc;
}


static int
PARSER_ENC_CODERANGE(rb_parser_string_t *str)
{
    return str->coderange;
}

static void
PARSER_ENC_CODERANGE_SET(rb_parser_string_t *str, int coderange)
{
    str->coderange = coderange;
}

static void
PARSER_ENCODING_CODERANGE_SET(rb_parser_string_t *str, rb_encoding *enc, enum rb_parser_string_coderange_type cr)
{
    rb_parser_string_set_encoding(str, enc);
    PARSER_ENC_CODERANGE_SET(str, cr);
}

static void
PARSER_ENC_CODERANGE_CLEAR(rb_parser_string_t *str)
{
    str->coderange = RB_PARSER_ENC_CODERANGE_UNKNOWN;
}

static bool
PARSER_ENC_CODERANGE_ASCIIONLY(rb_parser_string_t *str)
{
    return PARSER_ENC_CODERANGE(str) == RB_PARSER_ENC_CODERANGE_7BIT;
}

static bool
PARSER_ENC_CODERANGE_CLEAN_P(int cr)
{
    return cr == RB_PARSER_ENC_CODERANGE_7BIT || cr == RB_PARSER_ENC_CODERANGE_VALID;
}

static const char *
rb_parser_search_nonascii(const char *p, const char *e)
{
    const char *s = p;

    for (; s < e; s++) {
        if (*s & 0x80) return s;
    }

    return NULL;
}

static int
rb_parser_coderange_scan(struct parser_params *p, const char *ptr, rb_len_t len, rb_encoding *enc)
{
    const char *e = ptr + len;

    if (enc == rb_ascii8bit_encoding()) {
        /* enc is ASCII-8BIT.  ASCII-8BIT string never be broken. */
        ptr = rb_parser_search_nonascii(ptr, e);
        return ptr ? RB_PARSER_ENC_CODERANGE_VALID : RB_PARSER_ENC_CODERANGE_7BIT;
    }

    /* parser string encoding is always asciicompat */
    ptr = rb_parser_search_nonascii(ptr, e);
    if (!ptr) return RB_PARSER_ENC_CODERANGE_7BIT;
    for (;;) {
        int ret = rb_enc_precise_mbclen(ptr, e, enc);
        if (!MBCLEN_CHARFOUND_P(ret)) return RB_PARSER_ENC_CODERANGE_BROKEN;
        ptr += MBCLEN_CHARFOUND_LEN(ret);
        if (ptr == e) break;
        ptr = rb_parser_search_nonascii(ptr, e);
        if (!ptr) break;
    }

    return RB_PARSER_ENC_CODERANGE_VALID;
}

static int
rb_parser_enc_coderange_scan(struct parser_params *p, rb_parser_string_t *str, rb_encoding *enc)
{
    return rb_parser_coderange_scan(p, PARSER_STRING_PTR(str), PARSER_STRING_LEN(str), enc);
}

static int
rb_parser_enc_str_coderange(struct parser_params *p, rb_parser_string_t *str)
{
    int cr = PARSER_ENC_CODERANGE(str);

    if (cr == RB_PARSER_ENC_CODERANGE_UNKNOWN) {
        cr = rb_parser_enc_coderange_scan(p, str, rb_parser_str_get_encoding(str));
        PARSER_ENC_CODERANGE_SET(str, cr);
    }

    return cr;
}

static rb_parser_string_t *
rb_parser_enc_associate(struct parser_params *p, rb_parser_string_t *str, rb_encoding *enc)
{
    if (rb_parser_str_get_encoding(str) == enc)
        return str;
    if (!PARSER_ENC_CODERANGE_ASCIIONLY(str)) {
        PARSER_ENC_CODERANGE_CLEAR(str);
    }
    rb_parser_string_set_encoding(str, enc);
    return str;
}

static bool
rb_parser_is_ascii_string(struct parser_params *p, rb_parser_string_t *str)
{
    return rb_parser_enc_str_coderange(p, str) == RB_PARSER_ENC_CODERANGE_7BIT;
}

static void
rb_parser_str_modify(rb_parser_string_t *str)
{
    PARSER_ENC_CODERANGE_CLEAR(str);
}

static void
rb_parser_str_set_len(struct parser_params *p, rb_parser_string_t *str, rb_len_t len)
{
    rb_len_t capa;
    const int termlen = STRING_TERM_LEN(str);

    if (len > (capa = (rb_len_t)(rb_parser_str_capacity(str, termlen))) || len < 0) {
        rb_bug("probable buffer overflow: %"PRIdLEN" for %"PRIdLEN, len, capa);
    }

    int cr = PARSER_ENC_CODERANGE(str);
    if (cr == RB_PARSER_ENC_CODERANGE_UNKNOWN) {
        /* Leave unknown. */
    }
    else if (len > PARSER_STRING_LEN(str)) {
        PARSER_ENC_CODERANGE_SET(str, RB_PARSER_ENC_CODERANGE_UNKNOWN);
    }
    else if (len < PARSER_STRING_LEN(str)) {
        if (cr != RB_PARSER_ENC_CODERANGE_7BIT) {
            /* ASCII-only string is keeping after truncated.  Valid
             * and broken may be invalid or valid, leave unknown. */
            PARSER_ENC_CODERANGE_SET(str, RB_PARSER_ENC_CODERANGE_UNKNOWN);
        }
    }

    STRING_SET_LEN(str, len);
    STRING_TERM_FILL(str);
}

static rb_parser_string_t *
rb_parser_str_buf_cat(struct parser_params *p, rb_parser_string_t *str, const char *ptr, rb_len_t len)
{
    rb_parser_str_modify(str);
    if (len == 0) return 0;

    rb_len_t total, olen, off = -1;
    char *sptr;
    const int termlen = STRING_TERM_LEN(str);

    PARSER_STRING_GETMEM(str, sptr, olen);
    if (ptr >= sptr && ptr <= sptr + olen) {
        off = ptr - sptr;
    }

    if (olen > RB_LEN_MAX - len) {
        compile_error(p, "string sizes too big");
        return 0;
    }
    total = olen + len;
    PARSER_STRING_RESIZE_CAPA_TERM(p, str, total, termlen);
    sptr = PARSER_STRING_PTR(str);
    if (off != -1) {
        ptr = sptr + off;
    }
    memcpy(sptr + olen, ptr, len);
    STRING_SET_LEN(str, total);
    STRING_TERM_FILL(str);

    return str;
}

#define parser_str_cat(str, ptr, len) rb_parser_str_buf_cat(p, str, ptr, len)
#define parser_str_cat_cstr(str, lit) rb_parser_str_buf_cat(p, str, lit, strlen(lit))

static rb_parser_string_t *
rb_parser_enc_cr_str_buf_cat(struct parser_params *p, rb_parser_string_t *str, const char *ptr, rb_len_t len,
    rb_encoding *ptr_enc, int ptr_cr, int *ptr_cr_ret)
{
    int str_cr, res_cr;
    rb_encoding *str_enc, *res_enc;

    str_enc = rb_parser_str_get_encoding(str);
    str_cr = PARSER_STRING_LEN(str) ? PARSER_ENC_CODERANGE(str) : RB_PARSER_ENC_CODERANGE_7BIT;

    if (str_enc == ptr_enc) {
        if (str_cr != RB_PARSER_ENC_CODERANGE_UNKNOWN && ptr_cr == RB_PARSER_ENC_CODERANGE_UNKNOWN) {
            ptr_cr = rb_parser_coderange_scan(p, ptr, len, ptr_enc);
        }
    }
    else {
        /* parser string encoding is always asciicompat */
        if (ptr_cr == RB_PARSER_ENC_CODERANGE_UNKNOWN) {
            ptr_cr = rb_parser_coderange_scan(p, ptr, len, ptr_enc);
        }
        if (str_cr == RB_PARSER_ENC_CODERANGE_UNKNOWN) {
            if (str_enc == rb_ascii8bit_encoding() || ptr_cr != RB_PARSER_ENC_CODERANGE_7BIT) {
                str_cr = rb_parser_enc_str_coderange(p, str);
            }
        }
    }
    if (ptr_cr_ret)
        *ptr_cr_ret = ptr_cr;

    if (str_enc != ptr_enc &&
        str_cr != RB_PARSER_ENC_CODERANGE_7BIT &&
        ptr_cr != RB_PARSER_ENC_CODERANGE_7BIT) {
        goto incompatible;
    }

    if (str_cr == RB_PARSER_ENC_CODERANGE_UNKNOWN) {
        res_enc = str_enc;
        res_cr = RB_PARSER_ENC_CODERANGE_UNKNOWN;
    }
    else if (str_cr == RB_PARSER_ENC_CODERANGE_7BIT) {
        if (ptr_cr == RB_PARSER_ENC_CODERANGE_7BIT) {
            res_enc = str_enc;
            res_cr = RB_PARSER_ENC_CODERANGE_7BIT;
        }
        else {
            res_enc = ptr_enc;
            res_cr = ptr_cr;
        }
    }
    else if (str_cr == RB_PARSER_ENC_CODERANGE_VALID) {
        res_enc = str_enc;
        if (PARSER_ENC_CODERANGE_CLEAN_P(ptr_cr))
            res_cr = str_cr;
        else
            res_cr = ptr_cr;
    }
    else { /* str_cr == RB_PARSER_ENC_CODERANGE_BROKEN */
        res_enc = str_enc;
        res_cr = str_cr;
        if (0 < len) res_cr = RB_PARSER_ENC_CODERANGE_UNKNOWN;
    }

    if (len < 0) {
        compile_error(p, "negative string size (or size too big)");
        return 0;
    }
    parser_str_cat(str, ptr, len);
    PARSER_ENCODING_CODERANGE_SET(str, res_enc, res_cr);
    return str;

  incompatible:
    compile_error(p, "incompatible character encodings: %s and %s",
                  rb_enc_name(str_enc), rb_enc_name(ptr_enc));
    return 0;
}

static rb_parser_string_t *
rb_parser_enc_str_buf_cat(struct parser_params *p, rb_parser_string_t *str, const char *ptr, rb_len_t len,
    rb_encoding *ptr_enc)
{
    return rb_parser_enc_cr_str_buf_cat(p, str, ptr, len, ptr_enc, RB_PARSER_ENC_CODERANGE_UNKNOWN, NULL);
}


# define PARSER_ENC_STRING_GETMEM(str, ptrvar, lenvar, encvar) \
    ((ptrvar) = str->ptr,                            \
     (lenvar) = str->len,                            \
     (encvar) = str->enc)


/*
 * Do not call this directly.
 * Use rb_parser_ary_new_capa_for_XXX() instead.
 */


/*
 * Do not call this directly.
 * Use rb_parser_ary_push_XXX() instead.
 */


%}

%expect 0
%define api.pure
%define parse.error verbose
%printer {
    p3_print_semantic(p, p3_from_node((pm_node_t *)$$));
} <node> <node_fcall> <node_block> <node_lambda> <node_args>
%printer {
    p3_print_semantic(p, p3_semantic($$));
} <list> <value>
%printer {
    parse3_printf(p, "%"PRIsVALUE, rb_id2str($$));
} <id>
%printer {
    switch ($$->type) {
      case PM_INTEGER_NODE:
      case PM_FLOAT_NODE:
      case PM_RATIONAL_NODE:
      case PM_IMAGINARY_NODE:
        parse3_printf(p, "%+"PRIsVALUE, parse3_literal_value(p, $$));
        break;
      default:
        break;
    }
} tINTEGER tFLOAT tRATIONAL tIMAGINARY tSTRING_CONTENT tCHAR
%printer {
    parse3_printf(p, "$%"PRIu32, ((pm_numbered_reference_read_node_t *)$$)->number);
} tNTH_REF
%printer {
    pm_constant_id_t name = ((pm_back_reference_read_node_t *)$$)->name;
    const pm_constant_t *constant = pm_parser_constant_at(p->prism->parser, pm_constant_id_index(name));
    parse3_printf(p, "%.*s", (int)pm_constant_length(constant), pm_constant_start(constant));
} tBACK_REF
%printer {
    if ($$) parse3_printf(p, "block exits");
} <exits>

%destructor {
    pop_case_labels(p, $$);
} <labels>


%lex-param {struct parser_params *p}
%parse-param {struct parser_params *p}
%initial-action
{
    RUBY_SET_YYLLOC_OF_NONE(@$);
};
%after-shift after_shift
%before-reduce before_reduce
%after-reduce after_reduce
%after-shift-error-token after_shift_error_token
%after-pop-stack after_pop_stack

%union {
    pm_node_t *node;
    pm_call_node_t *node_fcall;
    pm_block_node_t *node_block;
    pm_lambda_node_t *node_lambda;
    pm_parameters_node_t *node_args;
    struct numparam_save numparam_save;
    struct def_head *def;
    struct block_exits *exits;
    struct p3_sequence *list;
    p3_value_t value;
    ID id;
    int num;
    st_table *tbl;
    struct case_labels *labels;
    const struct vtable *vars;
    struct rb_strterm_struct *strterm;
    struct lex_context ctxt;
    enum lex_state_e state;
}

%token <id>
        keyword_class        "'class'"
        keyword_module       "'module'"
        keyword_def          "'def'"
        keyword_undef        "'undef'"
        keyword_begin        "'begin'"
        keyword_rescue       "'rescue'"
        keyword_ensure       "'ensure'"
        keyword_end          "'end'"
        keyword_if           "'if'"
        keyword_unless       "'unless'"
        keyword_then         "'then'"
        keyword_elsif        "'elsif'"
        keyword_else         "'else'"
        keyword_case         "'case'"
        keyword_when         "'when'"
        keyword_while        "'while'"
        keyword_until        "'until'"
        keyword_for          "'for'"
        keyword_break        "'break'"
        keyword_next         "'next'"
        keyword_redo         "'redo'"
        keyword_retry        "'retry'"
        keyword_in           "'in'"
        keyword_do           "'do'"
        keyword_do_cond      "'do' for condition"
        keyword_do_block     "'do' for block"
        keyword_do_LAMBDA    "'do' for lambda"
        keyword_return       "'return'"
        keyword_yield        "'yield'"
        keyword_super        "'super'"
        keyword_self         "'self'"
        keyword_nil          "'nil'"
        keyword_true         "'true'"
        keyword_false        "'false'"
        keyword_and          "'and'"
        keyword_or           "'or'"
        keyword_not          "'not'"
        modifier_if          "'if' modifier"
        modifier_unless      "'unless' modifier"
        modifier_while       "'while' modifier"
        modifier_until       "'until' modifier"
        modifier_rescue      "'rescue' modifier"
        keyword_alias        "'alias'"
        keyword_defined      "'defined?'"
        keyword_BEGIN        "'BEGIN'"
        keyword_END          "'END'"
        keyword__LINE__      "'__LINE__'"
        keyword__FILE__      "'__FILE__'"
        keyword__ENCODING__  "'__ENCODING__'"

%token <id>   tIDENTIFIER    "local variable or method"
%token <id>   tFID           "method"
%token <id>   tGVAR          "global variable"
%token <id>   tIVAR          "instance variable"
%token <id>   tCONSTANT      "constant"
%token <id>   tCVAR          "class variable"
%token <id>   tLABEL         "label"
%token <node> tINTEGER       "integer literal"
%token <node> tFLOAT         "float literal"
%token <node> tRATIONAL      "rational literal"
%token <node> tIMAGINARY     "imaginary literal"
%token <node> tCHAR          "char literal"
%token <node> tNTH_REF       "numbered reference"
%token <node> tBACK_REF      "back reference"
%token <node> tSTRING_CONTENT "literal content"
%token <num>  tREGEXP_END
%token <num>  tDUMNY_END     "dummy end"

%type <node> singleton singleton_expr strings string string1 xstring regexp
%type <node> string_contents xstring_contents regexp_contents string_content
%type <node> words symbols qwords qsymbols word
%type <list> symbol_list word_list qword_list qsym_list
%type <node> literal numeric simple_numeric ssym dsym symbol cpath
%type <def> defn_head defs_head
%type <ctxt> k_def
%type <exits> block_open k_while k_until k_for allow_exits
%type <node> top_stmts top_stmt begin_block endless_arg endless_command
%type <node> bodystmt stmts stmt_or_begin stmt expr arg ternary primary
%type <node> command command_call command_call_value method_call
%type <node> expr_value expr_value_do arg_value primary_value rel_expr
%type <node_fcall> fcall
%type <node> if_tail opt_else opt_rescue exc_var opt_ensure
%type <list> case_body case_args exc_list
%type <value> cases
%type <list> args call_args opt_call_args
%type <node> arg_splat
%type <list> paren_args opt_paren_args
%type <node_args> args_tail block_args_tail
%type <list> command_args aref_args
%type <node> opt_block_arg block_arg
%type <node> var_ref var_lhs
%type <node> command_rhs arg_rhs
%type <node> command_asgn superclass block_call block_command
%type <list> mrhs
%type <value> mrhs_arg
%type <node_args> f_arglist f_opt_paren_args f_paren_args f_args f_empty_arg
%type <list> f_arg
%type <node> f_arg_item
%type <node> f_marg f_rest_marg
%type <list> f_margs
%type <list> assoc_list assocs undef_list
%type <node> assoc backref string_dvar
%type <value> for_var
%type <node_args> block_param opt_block_param
%type <node> opt_block_param_def block_param_def
%type <list> bv_decls opt_bv_decl
%type <id> do bvar
%type <node> lambda
%type <node_block> brace_body do_body
%type <node_lambda> lambda_body
%type <node> f_larglist
%type <node_args> f_largs largs_tail
%type <node_block> brace_block cmd_brace_block do_block
%type <node> lhs none fitem
%type <list> mlhs_head
%type <node> mlhs_item mlhs_node
%type <value> mlhs mlhs_inner
%type <list> mlhs_basic
%type <list> p_case_body
%type <value> p_cases
%type <node> p_top_expr p_top_expr_body
%type <node> p_expr p_as p_alt p_expr_basic
%type <list> p_find
%type <list> p_args p_args_head p_args_tail p_args_post p_arg
%type <node> p_rest
%type <node> p_value p_primitive p_variable p_var_ref p_expr_ref p_const
%type <list> p_kwargs p_kwarg p_kw
%type <id>   keyword_variable user_variable sym operation2 operation3
%type <id>   cname fname op f_norm_arg f_bad_arg
%type <node> f_rest_arg f_block_arg opt_comma
%type <node> f_kwrest
%type <id>   f_label f_arg_asgn call_op call_op2 reswords relop dot_or_colon
%type <node> p_kwrest p_kwnorest p_any_kwrest p_kw_label
%type <node> f_no_kwarg f_any_kwrest args_forward excessed_comma
%type <id>   nonlocal_var def_name
%type <ctxt> lex_ctxt begin_defined k_class k_module k_END k_rescue k_ensure after_rescue
%type <ctxt> p_in_kwarg p_alt_begin
%type <tbl>  p_lparen p_lbracket p_pktbl p_pvtbl
%type <num>  max_numparam term terms then
%type <numparam_save> numparam
%type <id>   it_id
%token END_OF_INPUT 0	"end-of-input"
%token <id> '.'

/* escaped chars, should be ignored otherwise */
%token <id> '\\'	"backslash"
%token tSP		"escaped space"
%token <id> '\t' 	"escaped horizontal tab"
%token <id> '\f'	"escaped form feed"
%token <id> '\r'	"escaped carriage return"
%token <id> '\13'	"escaped vertical tab"
%token tUPLUS		RUBY_TOKEN(UPLUS)  "unary+"
%token tUMINUS		RUBY_TOKEN(UMINUS) "unary-"
%token tPOW		RUBY_TOKEN(POW)    "**"
%token tCMP		RUBY_TOKEN(CMP)    "<=>"
%token tEQ		RUBY_TOKEN(EQ)     "=="
%token tEQQ		RUBY_TOKEN(EQQ)    "==="
%token tNEQ		RUBY_TOKEN(NEQ)    "!="
%token tGEQ		RUBY_TOKEN(GEQ)    ">="
%token tLEQ		RUBY_TOKEN(LEQ)    "<="
%token tANDOP		RUBY_TOKEN(ANDOP)  "&&"
%token tOROP		RUBY_TOKEN(OROP)   "||"
%token tMATCH		RUBY_TOKEN(MATCH)  "=~"
%token tNMATCH		RUBY_TOKEN(NMATCH) "!~"
%token tDOT2		RUBY_TOKEN(DOT2)   ".."
%token tDOT3		RUBY_TOKEN(DOT3)   "..."
%token tBDOT2		RUBY_TOKEN(BDOT2)   "(.."
%token tBDOT3		RUBY_TOKEN(BDOT3)   "(..."
%token tAREF		RUBY_TOKEN(AREF)   "[]"
%token tASET		RUBY_TOKEN(ASET)   "[]="
%token tLSHFT		RUBY_TOKEN(LSHFT)  "<<"
%token tRSHFT		RUBY_TOKEN(RSHFT)  ">>"
%token <id> tANDDOT	RUBY_TOKEN(ANDDOT) "&."
%token <id> tCOLON2	RUBY_TOKEN(COLON2) "::"
%token tCOLON3		":: at EXPR_BEG"
%token <id> tOP_ASGN	"operator-assignment" /* +=, -=  etc. */
%token tASSOC		"=>"
%token tLPAREN		"("
%token tLPAREN_ARG	"( arg"
%token tLBRACK		"["
%token tLBRACE		"{"
%token tLBRACE_ARG	"{ arg"
%token tSTAR		"*"
%token tDSTAR		"**arg"
%token tAMPER		"&"
%token <num> tLAMBDA	"->"
%token tSYMBEG		"symbol literal"
%token tSTRING_BEG	"string literal"
%token tXSTRING_BEG	"backtick literal"
%token tREGEXP_BEG	"regexp literal"
%token tWORDS_BEG	"word list"
%token tQWORDS_BEG	"verbatim word list"
%token tSYMBOLS_BEG	"symbol list"
%token tQSYMBOLS_BEG	"verbatim symbol list"
%token tSTRING_END	"terminator"
%token tSTRING_DEND	"'}'"
%token <state> tSTRING_DBEG "'#{'"
%token tSTRING_DVAR tLAMBEG tLABEL_END

%token tIGNORED_NL tCOMMENT tEMBDOC_BEG tEMBDOC tEMBDOC_END
%token tHEREDOC_BEG tHEREDOC_END k__END__

/*
 *	precedence table
 */

%nonassoc tLOWEST
%nonassoc tLBRACE_ARG

%nonassoc  modifier_if modifier_unless modifier_while modifier_until keyword_in
%left  keyword_or keyword_and
%right keyword_not
%nonassoc keyword_defined
%right '=' tOP_ASGN
%left modifier_rescue
%right '?' ':'
%nonassoc tDOT2 tDOT3 tBDOT2 tBDOT3
%left  tOROP
%left  tANDOP
%nonassoc  tCMP tEQ tEQQ tNEQ tMATCH tNMATCH
%left  '>' tGEQ '<' tLEQ
%left  '|' '^'
%left  '&'
%left  tLSHFT tRSHFT
%left  '+' '-'
%left  '*' '/' '%'
%right tUMINUS_NUM tUMINUS
%right tPOW
%right '!' '~' tUPLUS

%token tLAST_TOKEN

/*
 *	inlining rules
 */
%rule %inline ident_or_const
                : tIDENTIFIER
                | tCONSTANT
                ;

%rule %inline user_or_keyword_variable
                : user_variable
                | keyword_variable
                ;

/*
 *	parameterizing rules
 */
%rule asgn(rhs) <node>
                : lhs '=' lex_ctxt rhs
                    {
                        $$ = node_assign(p, p3_from_node($1), p3_semantic($4), $3.shareable_constant_value, &@$, &@2);
                    /*% ripper: assign!($:1, $:4) %*/
                    }
                ;

%rule args_tail_basic(value, trailing) <node_args>
                : f_kwarg(value) ',' f_kwrest opt_f_block_arg(trailing)
                    {
                        $$ = new_args_tail(p, $1, $3, $4, &@$);
                    /*% ripper: [$:1, $:3, $:4] %*/
                    }
                | f_kwarg(value) opt_f_block_arg(trailing)
                    {
                        $$ = new_args_tail(p, $1, NULL, $2, &@$);
                    /*% ripper: [$:1, Qnil, $:2] %*/
                    }
                | f_any_kwrest opt_f_block_arg(trailing)
                    {
                        $$ = new_args_tail(p, NULL, $1, $2, &@$);
                    /*% ripper: [Qnil, $:1, $:2] %*/
                    }
                | f_block_arg
                    {
                        $$ = new_args_tail(p, NULL, NULL, $1, &@$);
                    /*% ripper: [Qnil, Qnil, $:1] %*/
                    }
                ;

%rule opt_f_block_arg(trailing) <node>
                : ',' f_block_arg
                    {
                        $$ = $2;
                    /*% ripper: $:2 %*/
                    }
                | trailing
                ;

%rule def_endless_method(bodystmt) <node>
                : defn_head[head] f_opt_paren_args[args] '=' bodystmt
                    {
                        endless_method_name(p, $head->name, &@head);
                        restore_defun(p, $head);
                        $$ = new_bodystmt(p, $bodystmt, NULL, NULL, NULL, &@$, NULL);
                        $$ = NEW_DEFN($head, $args, $$, true, &@$, &@3);
                    /*% ripper: bodystmt!($:bodystmt, Qnil, Qnil, Qnil) %*/
                    /*% ripper: def!($:head, $:args, $:$) %*/
                        local_pop(p);
                    }
                | defs_head[head] f_opt_paren_args[args] '=' bodystmt
                    {
                        endless_method_name(p, $head->name, &@head);
                        restore_defun(p, $head);
                        $$ = new_bodystmt(p, $bodystmt, NULL, NULL, NULL, &@$, NULL);
                        $$ = NEW_DEFS($head, $args, $$, true, &@$, &@3);
                    /*% ripper: bodystmt!($:bodystmt, Qnil, Qnil, Qnil) %*/
                    /*% ripper: defs!(*$:head[0..2], $:args, $:$) %*/
                        local_pop(p);
                    }
                ;

%rule compstmt(stmts) <node>
                    : stmts terms?
                        {
                            void_stmts(p, $$ = $stmts);
                            struct parse3_statements *body = (struct parse3_statements *)$$;
                            body->trailing_semicolon = @2.length && $<num>2;
                            body->end_offset = statement_end_offset(&@2, body->trailing_semicolon);
                        }
                    ;

%rule f_opt(value) <node>
                : f_arg_asgn f_eq value
                    {
                        p->ctxt.in_argdef = 1;
                        $$ = NEW_OPT_ARG($1, $3, &@2, &@$, &@1);
                    /*% ripper: [$:$, $:3] %*/
                    }
                ;

%rule f_opt_arg(value) <list>
                : f_opt(value)
                    {
                        $$ = p3_to_sequence(p3_values(p, 1, p3_from_node($1)));
                    /*% ripper: rb_ary_new3(1, $:1) %*/
                    }
                | f_opt_arg(value) ',' f_opt(value)
                    {
                        $$ = p3_to_sequence(p3_sequence_push(p, p3_from_sequence($1), p3_from_node($3)));
                    /*% ripper: rb_ary_push($:1, $:3) %*/
                    }
                ;

%rule f_kw(value) <node>
                : f_label value
                    {
                        p->ctxt.in_argdef = 1;
                        $$ = NEW_KW_ARG($1, $value, &@$, &@1);
                    /*% ripper: [$:$, $:value] %*/
                    }
                | f_label
                    {
                        p->ctxt.in_argdef = 1;
                        $$ = NEW_KW_ARG($1, NULL, &@$, &@1);
                    /*% ripper: [$:$, 0] %*/
                    }
                ;

%rule f_kwarg(value) <list>
                : f_kw(value)
                    {
                        $$ = p3_to_sequence(p3_values(p, 1, p3_from_node($1)));
                    /*% ripper: rb_ary_new3(1, $:1) %*/
                    }
                | f_kwarg(value) ',' f_kw(value)
                    {
                        $$ = p3_to_sequence(p3_sequence_push(p, p3_from_sequence($1), p3_from_node($3)));
                    /*% ripper: rb_ary_push($:1, $:3) %*/
                    }
                ;

%rule mlhs_items(item) <list>
                : item
                    {
                        $$ = new_list_with_item(p, $1);
                    /*% ripper: mlhs_add!(mlhs_new!, $:1) %*/
                    }
                | mlhs_items(item) ',' item
                    {
                        $$ = list_append(p, $1, p3_semantic($3), &@$);
                    /*% ripper: mlhs_add!($:1, $:3) %*/
                    }
                ;

%rule op_asgn(rhs) <node>
                : var_lhs tOP_ASGN lex_ctxt rhs
                    {
                        $$ = new_op_assign(p, $var_lhs, $tOP_ASGN, $rhs, $lex_ctxt.shareable_constant_value, &@$, &@tOP_ASGN);
                    /*% ripper: opassign!($:var_lhs, $:tOP_ASGN, $:rhs) %*/
                    }
                | primary_value '['[lbracket] opt_call_args rbracket tOP_ASGN lex_ctxt rhs
                    {
                        $$ = new_ary_op_assign(p, $primary_value, $opt_call_args, $tOP_ASGN, $rhs, &@$, &@lbracket, &@rbracket, &@tOP_ASGN);
                    /*% ripper: opassign!(aref_field!($:primary_value, $:opt_call_args), $:tOP_ASGN, $:rhs) %*/
                    }
                | primary_value call_op tIDENTIFIER tOP_ASGN lex_ctxt rhs
                    {
                        $$ = new_attr_op_assign(p, $primary_value, $call_op, $tIDENTIFIER, $tOP_ASGN, $rhs, &@$, &@call_op, &@tIDENTIFIER, &@tOP_ASGN);
                    /*% ripper: opassign!(field!($:primary_value, $:call_op, $:tIDENTIFIER), $:tOP_ASGN, $:rhs) %*/
                    }
                | primary_value call_op tCONSTANT tOP_ASGN lex_ctxt rhs
                    {
                        $$ = new_attr_op_assign(p, $primary_value, $call_op, $tCONSTANT, $tOP_ASGN, $rhs, &@$, &@call_op, &@tCONSTANT, &@tOP_ASGN);
                    /*% ripper: opassign!(field!($:primary_value, $:call_op, $:tCONSTANT), $:tOP_ASGN, $:rhs) %*/
                    }
                | primary_value tCOLON2 tIDENTIFIER tOP_ASGN lex_ctxt rhs
                    {
                        $$ = new_attr_op_assign(p, $primary_value, idCOLON2, $tIDENTIFIER, $tOP_ASGN, $rhs, &@$, &@tCOLON2, &@tIDENTIFIER, &@tOP_ASGN);
                    /*% ripper: opassign!(field!($:primary_value, $:tCOLON2, $:tIDENTIFIER), $:tOP_ASGN, $:rhs) %*/
                    }
                | primary_value tCOLON2 tCONSTANT tOP_ASGN lex_ctxt rhs
                    {
                        $$ = new_op_assign(p, NEW_COLON2(P3_CONST_PATH_FIELD, $primary_value, $tCONSTANT, &@$, &@2, &@tCONSTANT), $tOP_ASGN, $rhs, $lex_ctxt.shareable_constant_value, &@$, &@tOP_ASGN);
                    /*% ripper: opassign!(const_path_field!($:primary_value, $:tCONSTANT), $:tOP_ASGN, $:rhs) %*/
                    }
                | tCOLON3 tCONSTANT tOP_ASGN lex_ctxt rhs
                    {
                        $$ = new_op_assign(p, NEW_COLON3(P3_TOP_CONST_FIELD, $tCONSTANT, &@$, &@1, &@tCONSTANT), $tOP_ASGN, $rhs, $lex_ctxt.shareable_constant_value, &@$, &@tOP_ASGN);
                    /*% ripper: opassign!(top_const_field!($:tCONSTANT), $:tOP_ASGN, $:rhs) %*/
                    }
                | backref tOP_ASGN lex_ctxt rhs
                    {
                        VALUE MAYBE_UNUSED(e) = parse3_backref_error(p, $backref);
                        $$ = NULL;
                    /*% ripper[error]: assign_error!(?e, opassign!(var_field!($:backref), $:tOP_ASGN, $:rhs)) %*/
                    }
                ;

%rule opt_args_tail(tail, trailing) <node_args>
                : ',' tail
                    {
                        $$ = $tail;
                    /*% ripper: $:tail %*/
                    }
                | trailing
                    {
                        $$ = new_args_tail(p, NULL, NULL, NULL, &@$);
                    /*% ripper: [Qnil, Qnil, Qnil] %*/
                    }
                ;

%rule range_expr(range) <node>
                : range tDOT2 range
                    {
                        value_expr(p, $1);
                        value_expr(p, $3);
                        $$ = NEW_DOT2($1, $3, &@$, &@2);
                    /*% ripper: dot2!($:1, $:3) %*/
                    }
                | range tDOT3 range
                    {
                        value_expr(p, $1);
                        value_expr(p, $3);
                        $$ = NEW_DOT3($1, $3, &@$, &@2);
                    /*% ripper: dot3!($:1, $:3) %*/
                    }
                | range tDOT2
                    {
                        value_expr(p, $1);
                        $$ = NEW_DOT2($1, NULL, &@$, &@2);
                    /*% ripper: dot2!($:1, Qnil) %*/
                    }
                | range tDOT3
                    {
                        value_expr(p, $1);
                        $$ = NEW_DOT3($1, NULL, &@$, &@2);
                    /*% ripper: dot3!($:1, Qnil) %*/
                    }
                | tBDOT2 range
                    {
                        value_expr(p, $2);
                        $$ = NEW_DOT2(NULL, $2, &@$, &@1);
                    /*% ripper: dot2!(Qnil, $:2) %*/
                    }
                | tBDOT3 range
                    {
                        value_expr(p, $2);
                        $$ = NEW_DOT3(NULL, $2, &@$, &@1);
                    /*% ripper: dot3!(Qnil, $:2) %*/
                    }
                ;

%rule value_expr(value) <node>
                : value
                    {
                        value_expr(p, $1);
                        $$ = $1;
                    }
                ;

%rule words(begin, word_list) <node>
                : begin ' '+ word_list tSTRING_END
                    {
                        $$ = new_array(p, $word_list, &@$, &@begin, &@tSTRING_END);
                    /*% ripper: array!($:word_list) %*/
                    }
                ;

%%
program		:  {
                        SET_LEX_STATE(EXPR_BEG);
                        local_push(p, ifndef_ripper(1)+0);
                        /* jumps are possible in the top-level loop. */
                        if (!ifndef_ripper((p->prism->parser->command_line & (PM_OPTIONS_COMMAND_LINE_N | PM_OPTIONS_COMMAND_LINE_P))) + 0)
                            init_block_exit(p);
                    }
                  compstmt(top_stmts)
                    {
                        if ($2 && (!p->prism->options || !p->prism->options->scopes_count)) {
                            /* last expression should not be void */
                            void_expr(p, $2);
                        }
                        p->prism->result = p3_new_program(p, $2, &@$);
                    /*% ripper[final]: program!($:2) %*/
                        local_pop(p);
                    }
                ;

top_stmts	: none
                    {
                        $$ = p3_new_statements(p, &@$);
                    /*% ripper: stmts_add!(stmts_new!, void_stmt!) %*/
                    }
                | top_stmt
                    {
                        $$ = block_append(p, p3_new_statements(p, &@$), newline_node($1), true, false);
                    /*% ripper: stmts_add!(stmts_new!, $:1) %*/
                    }
                | top_stmts terms top_stmt
                    {
                        $$ = block_append(p, $1, newline_node($3), false, $2);
                    /*% ripper: stmts_add!($:1, $:3) %*/
                    }
                ;

top_stmt	: stmt
                    {
                        clear_block_exit(p, true);
                        $$ = $1;
                    }
                | keyword_BEGIN begin_block
                    {
                        $$ = $2;
                        ((pm_pre_execution_node_t *)$$)->keyword_loc = @1;
                        $$->location = @$;
                    /*% ripper: $:2 %*/
                    }
                ;

block_open	: '{' {$$ = init_block_exit(p);};

begin_block	: block_open compstmt(top_stmts) '}'
                    {
                        restore_block_exit(p, $block_open);
                        $$ = new_preexe(p, $compstmt, &@$, &@block_open, &@3);
                    /*% ripper: BEGIN!($:compstmt) %*/
                    }
                ;

bodystmt	: compstmt(stmts)[body]
                  lex_ctxt[ctxt]
                  opt_rescue
                  k_else
                    {
                        if (!$opt_rescue) yyerror1(&@k_else, "else without rescue is useless");
                        next_rescue_context(&p->ctxt, &$ctxt, after_else);
                    }
                  compstmt(stmts)[elsebody]
                    {
                        next_rescue_context(&p->ctxt, &$ctxt, after_ensure);
                    }
                  opt_ensure
                    {
                        $$ = new_bodystmt(p, $body, $opt_rescue, $elsebody, $opt_ensure, &@$, &@k_else);
                    /*% ripper: bodystmt!($:body, $:opt_rescue, $:elsebody, $:opt_ensure) %*/
                    }
                | compstmt(stmts)[body]
                  lex_ctxt[ctxt]
                  opt_rescue
                    {
                        next_rescue_context(&p->ctxt, &$ctxt, after_ensure);
                    }
                  opt_ensure
                    {
                        $$ = new_bodystmt(p, $body, $opt_rescue, NULL, $opt_ensure, &@$, NULL);
                    /*% ripper: bodystmt!($:body, $:opt_rescue, Qnil, $:opt_ensure) %*/
                    }
                ;

stmts		: none
                    {
                        $$ = p3_new_statements(p, &@$);
                    /*% ripper: stmts_add!(stmts_new!, void_stmt!) %*/
                    }
                | stmt_or_begin
                    {
                        $$ = block_append(p, p3_new_statements(p, &@$), newline_node($1), true, false);
                    /*% ripper: stmts_add!(stmts_new!, $:1) %*/
                    }
                | stmts terms stmt_or_begin
                    {
                        $$ = block_append(p, $1, newline_node($3), false, $2);
                    /*% ripper: stmts_add!($:1, $:3) %*/
                    }
                ;

stmt_or_begin	: stmt
                | keyword_BEGIN
                    {
                        yyerror1(&@1, "BEGIN is permitted only at toplevel");
                    }
                  begin_block
                    {
                        $$ = $3;
                    }
                ;

allow_exits	: {$$ = allow_block_exit(p);};

k_END		: keyword_END lex_ctxt
                    {
                        if (p->ctxt.in_def) {
                            rb_warn0("END in method; use at_exit");
                        }
                        $$ = $2;
                        p->ctxt.in_rescue = before_rescue;
                    /*% ripper: $:2 %*/
                    };

stmt		: keyword_alias[kw] fitem[new] {SET_LEX_STATE(EXPR_FNAME|EXPR_FITEM);} fitem[old]
                    {
                        $$ = NEW_ALIAS($new, $old, &@$, &@kw);
                    /*% ripper: alias!($:new, $:old) %*/
                    }
                | keyword_alias[kw] tGVAR[new] tGVAR[old]
                    {
                        $$ = NEW_VALIAS($new, gettable(p, $old, &@old), &@$, &@kw, &@new);
                    /*% ripper: var_alias!($:new, $:old) %*/
                    }
                | keyword_alias[kw] tGVAR[new] tBACK_REF[old]
                    {
                        $$ = NEW_VALIAS($new, $old, &@$, &@kw, &@new);
                    /*% ripper: var_alias!($:new, $:old) %*/
                    }
                | keyword_alias tGVAR tNTH_REF[nth]
                    {
                        static const char mesg[] = "can't make alias for the number variables";
                    /*%%%*/
                        yyerror1(&@nth, mesg);
                    /*% %*/
                        $$ = NULL;
                    /*% ripper[error]: alias_error!(ERR_MESG(), $:nth) %*/
                    }
                | keyword_undef[kw] undef_list[list]
                    {
                        $$ = NEW_UNDEF($list, &@$, &@kw);
                    /*% ripper: undef!($:list) %*/
                    }
                | stmt[body] modifier_if[mod] expr_value[cond]
                    {
                        $$ = new_if(p, P3_IF_MOD, $cond, $body, NULL, &@$, &@mod, NULL, NULL);
                    /*% ripper: if_mod!($:cond, $:body) %*/
                    }
                | stmt[body] modifier_unless[mod] expr_value[cond]
                    {
                        $$ = new_unless(p, P3_UNLESS_MOD, $cond, $body, NULL, &@$, &@mod, NULL, NULL);
                    /*% ripper: unless_mod!($:cond, $:body) %*/
                    }
                | stmt[body] modifier_while[mod] expr_value[cond_expr]
                    {
                        clear_block_exit(p, false);
                        $$ = NEW_WHILE(P3_WHILE_MOD, cond(p, $cond_expr), $body, &@$, &@mod, NULL, NULL);
                    /*% ripper: while_mod!($:cond_expr, $:body) %*/
                    }
                | stmt[body] modifier_until[mod] expr_value[cond_expr]
                    {
                        clear_block_exit(p, 0);
                        $$ = NEW_UNTIL(P3_UNTIL_MOD, cond(p, $cond_expr), $body, &@$, &@mod, NULL, NULL);
                    /*% ripper: until_mod!($:cond_expr, $:body) %*/
                    }
                | stmt[body] modifier_rescue[mod] after_rescue[ctxt] stmt[resbody]
                    {
                        p->ctxt.in_rescue = $ctxt.in_rescue;
                        $$ = new_rescue_mod(p, $body, $resbody, &@$, &@mod);
                    /*% ripper: rescue_mod!($:body, $:resbody) %*/
                    }
                | k_END[k_end] block_open[lbrace] compstmt(stmts)[body] '}'[rbrace]
                    {
                        clear_block_exit(p, true);
                        restore_block_exit(p, $block_open);
                        p->ctxt.in_rescue = $k_end.in_rescue;
                        $$ = NEW_POSTEXE($body, &@$, &@k_end, &@lbrace, &@rbrace);
                    /*% ripper: END!($:body) %*/
                    }
                | command_asgn
                | mlhs[lhs] '=' lex_ctxt[ctxt] command_call_value[rhs]
                    {
                        $$ = node_assign(p, $lhs, p3_from_node($rhs), $ctxt.shareable_constant_value, &@$, &@2);
                    /*% ripper: massign!($:lhs, $:rhs) %*/
                    }
                | asgn(mrhs)
                | mlhs[lhs] '=' lex_ctxt[lex_ctxt] mrhs_arg[mrhs_arg] modifier_rescue[modifier_rescue]
                  after_rescue[after_rescue] stmt[resbody]
                    {
                        p->ctxt.in_rescue = $after_rescue.in_rescue;
                        $$ = node_assign(p, $lhs, p3_from_node(new_rescue_mod(p, p3_as_node(p, $mrhs_arg), $resbody, &@$, &@modifier_rescue)), $lex_ctxt.shareable_constant_value, &@$, &@2);
                    /*% ripper: massign!($:lhs, rescue_mod!($:mrhs_arg, $:resbody)) %*/
                    }
                | mlhs[lhs] '=' lex_ctxt[ctxt] mrhs_arg[rhs]
                    {
                        $$ = node_assign(p, $lhs, $rhs, $ctxt.shareable_constant_value, &@$, &@2);
                    /*% ripper: massign!($:lhs, $:rhs) %*/
                    }
                | expr
                | error
                    {
                        $$ = NEW_ERROR(&@$);
                    }
                ;

command_asgn	: asgn(command_rhs)
                | op_asgn(command_rhs)
                | def_endless_method(endless_command)
                ;

endless_command : command
                | endless_command modifier_rescue after_rescue arg
                    {
                        p->ctxt.in_rescue = $3.in_rescue;
                        $$ = new_rescue_mod(p, $1, $4, &@$, &@2);
                    /*% ripper: rescue_mod!($:1, $:4) %*/
                    }
                | keyword_not '\n'? endless_command
                    {
                        $$ = call_uni_op(p, idNOT, method_cond(p, $3), &@$, &@1, NULL, NULL);
                    /*% ripper: unary!(ID2VAL(idNOT), $:3) %*/
                    }
                ;

command_rhs	: command_call_value   %prec tOP_ASGN
                | command_call_value modifier_rescue after_rescue stmt
                    {
                        p->ctxt.in_rescue = $3.in_rescue;
                        $$ = new_rescue_mod(p, $1, $4, &@$, &@2);
                    /*% ripper: rescue_mod!($:1, $:4) %*/
                    }
                | command_asgn
                ;

expr		: command_call
                | expr[left] keyword_and[op] expr[right]
                    {
                        $$ = logop(p, idAND, $left, $right, &@op, &@$);
                    /*% ripper: binary!($:left, ID2VAL(idAND), $:right) %*/
                    }
                | expr[left] keyword_or[op] expr[right]
                    {
                        $$ = logop(p, idOR, $left, $right, &@op, &@$);
                    /*% ripper: binary!($:left, ID2VAL(idOR), $:right) %*/
                    }
                | keyword_not[not] '\n'? expr[arg]
                    {
                        $$ = call_uni_op(p, idNOT, method_cond(p, $arg), &@$, &@1, NULL, NULL);
                    /*% ripper: unary!(ID2VAL(idNOT), $:arg) %*/
                    }
                | '!'[not] command_call[arg]
                    {
                        $$ = call_uni_op(p, '!', method_cond(p, $arg), &@$, &@1, NULL, NULL);
                    /*% ripper: unary!(ID2VAL('\'!\''), $:arg) %*/
                    }
                | arg tASSOC[assoc]
                    {
                        value_expr(p, $arg);
                    }
                  p_in_kwarg[ctxt] p_pvtbl p_pktbl
                  p_top_expr_body[body]
                    {
                        pop_pktbl(p, $p_pktbl);
                        pop_pvtbl(p, $p_pvtbl);
                        p->ctxt.in_kwarg = $ctxt.in_kwarg;
                        p->ctxt.in_alt_pattern = $ctxt.in_alt_pattern;
                        p->ctxt.capture_in_pattern = $ctxt.capture_in_pattern;
                        $$ = new_match(p, $arg, $body, true, &@$, &@assoc);
                    /*% ripper: case!($:arg, in!($:body, Qnil, Qnil)) %*/
                    }
                | arg keyword_in
                    {
                        value_expr(p, $arg);
                    }
                  p_in_kwarg[ctxt] p_pvtbl p_pktbl
                  p_top_expr_body[body]
                    {
                        pop_pktbl(p, $p_pktbl);
                        pop_pvtbl(p, $p_pvtbl);
                        p->ctxt.in_kwarg = $ctxt.in_kwarg;
                        p->ctxt.in_alt_pattern = $ctxt.in_alt_pattern;
                        p->ctxt.capture_in_pattern = $ctxt.capture_in_pattern;
                        $$ = new_match(p, $arg, $body, false, &@$, &@keyword_in);
                    /*% ripper: case!($:arg, in!($:body, Qnil, Qnil)) %*/
                    }
                | arg %prec tLBRACE_ARG
                ;

def_name	: fname
                    {
                        numparam_name(p, $fname);
                        local_push(p, 0);
                        p->ctxt.in_def = 1;
                        p->ctxt.in_rescue = before_rescue;
                        p->ctxt.cant_return = 0;
                        $$ = $fname;
                    }
                ;

defn_head	: k_def def_name
                    {
                        $$ = new_def_head(p, NULL, $def_name, $k_def, &@k_def, NULL, &@def_name);
                        $$->exits = init_block_exit(p);
                    /*% ripper: $:def_name %*/
                    }
                ;

defs_head	: k_def singleton dot_or_colon
                    {
                        SET_LEX_STATE(EXPR_FNAME);
                    }
                  def_name
                    {
                        SET_LEX_STATE(EXPR_ENDFN|EXPR_LABEL);
                        $$ = new_def_head(p, $singleton, $def_name, $k_def, &@k_def, &@dot_or_colon, &@def_name);
                        $$->exits = init_block_exit(p);
                    /*% ripper: [$:singleton, $:dot_or_colon, $:def_name] %*/
                    }
                ;

expr_value	: value_expr(expr)
                | error
                    {
                        $$ = NEW_ERROR(&@$);
                    }
                ;

expr_value_do	: {COND_PUSH(1);} expr_value do {COND_POP();}
                    {
                        $$ = $2;
                        @$ = $do == keyword_do_cond ? @do : (pm_location_t){PM_LOCATION_END(&@do), 0};
                    /*% ripper: $:2 %*/
                    }
                ;

command_call	: command
                | block_command
                ;

command_call_value	: value_expr(command_call)
                    ;

block_command	: block_call
                | block_call call_op2 operation2 command_args
                    {
                        $$ = method_add_arg(p, new_call(p, $1, $2, $3, NULL, &@$, &@2, &@3), $4, &@$);
                    /*% ripper: method_add_arg!(call!($:1, $:2, $:3), $:4) %*/
                    }
                ;

cmd_brace_block	: tLBRACE_ARG brace_body '}'
                    {
                        $$ = $2;
                        set_embraced_location(p, $$, &@1, &@3);
                    /*% ripper: $:2 %*/
                    }
                ;

fcall		: operation
                    {
                        $$ = NEW_FCALL($1, &@$);
                    /*% ripper: $:1 %*/
                    }
                ;

command		: fcall command_args       %prec tLOWEST
                    {
                        $$ = method_add_arg(p, &$1->base, $2, &@$);
                    /*% ripper: command!($:1, $:2) %*/
                    }
                | fcall command_args cmd_brace_block
                    {
                        pm_node_t *call = method_add_arg(p, &$1->base, $2, &@$);
                        block_dup_check(p, call, $3);
                        $$ = method_add_block(p, call, $3, &@$);
                    /*% ripper: method_add_block!(command!($:1, $:2), $:3) %*/
                    }
                | primary_value call_op operation2 command_args	%prec tLOWEST
                    {
                        $$ = new_command_qcall(p, $2, $1, $3, $4, 0, &@3, &@$, &@2);
                    /*% ripper: command_call!($:1, $:2, $:3, $:4) %*/
                    }
                | primary_value call_op operation2 command_args cmd_brace_block
                    {
                        $$ = new_command_qcall(p, $2, $1, $3, $4, $5, &@3, &@$, &@2);
                    /*% ripper: method_add_block!(command_call!($:1, $:2, $:3, $:4), $:5) %*/
                    }
                | primary_value tCOLON2 operation2 command_args	%prec tLOWEST
                    {
                        $$ = new_command_qcall(p, idCOLON2, $1, $3, $4, 0, &@3, &@$, &@2);
                    /*% ripper: command_call!($:1, $:2, $:3, $:4) %*/
                    }
                | primary_value tCOLON2 operation2 command_args cmd_brace_block
                    {
                        $$ = new_command_qcall(p, idCOLON2, $1, $3, $4, $5, &@3, &@$, &@2);
                    /*% ripper: method_add_block!(command_call!($:1, $:2, $:3, $:4), $:5) %*/
                    }
                | primary_value tCOLON2 tCONSTANT '{' brace_body '}'
                    {
                        set_embraced_location(p, $5, &@4, &@6);
                        $$ = new_command_qcall(p, idCOLON2, $1, $3, 0, $5, &@3, &@$, &@2);
                    /*% ripper: method_add_block!(command_call!($:1, $:2, $:3, Qnil), $:5) %*/
                    }
                | keyword_super command_args
                    {
                        $$ = NEW_SUPER($2, &@$, &@1);
                    /*% ripper: super!($:2) %*/
                    }
                | k_yield command_args
                    {
                        $$ = NEW_YIELD($2, &@$, &@1);
                    /*% ripper: yield!($:2) %*/
                    }
                | k_return_arg call_args
                    {
                        CMDARG_POP();
                        $$ = NEW_RETURN(ret_args(p, $2), &@$, &@1);
                    /*% ripper: return!($:2) %*/
                    }
                | k_break_arg call_args
                    {
                        CMDARG_POP();
                        $$ = add_block_exit(p, NEW_BREAK(ret_args(p, $2), &@$, &@1), &@$);
                    /*% ripper: break!($:2) %*/
                    }
                | k_next_arg call_args
                    {
                        CMDARG_POP();
                        $$ = add_block_exit(p, NEW_NEXT(ret_args(p, $2), &@$, &@1), &@$);
                    /*% ripper: next!($:2) %*/
                    }
                ;

mlhs		: mlhs_basic
                    {
                        $$ = p3_from_sequence($1);

                    }
                | tLPAREN mlhs_inner rparen
                    {
                        $$ = p3_from_node(new_mlhs_paren(p, $2, &@$, &@1, &@3));
                    /*% ripper: mlhs_paren!($:2) %*/
                    }
                ;

mlhs_inner	: mlhs_basic
                    {
                        $$ = p3_from_sequence($1);

                    }
                | tLPAREN mlhs_inner rparen
                    {
                        $$ = p3_from_node(new_mlhs_paren(p, $2, &@$, &@1, &@3));
                    /*% ripper: mlhs_paren!($:2) %*/
                    }
                ;

mlhs_basic	: mlhs_head
                    {
                        $$ = $1;
                    /*% ripper: $:1 %*/
                    }
                | mlhs_head mlhs_item
                    {
                        $$ = list_append(p, $1, p3_from_node($2), &@$);
                    /*% ripper: mlhs_add!($:1, $:2) %*/
                    }
                | mlhs_head tSTAR mlhs_node
                    {
                        $$ = args_add_star(p, p3_from_sequence($1), $3, &@$, &@tSTAR);
                    /*% ripper: mlhs_add_star!($:1, $:3) %*/
                    }
                | mlhs_head tSTAR mlhs_node ',' mlhs_items(mlhs_item)
                    {
                        $$ = mlhs_add_post(p, args_add_star(p, p3_from_sequence($1), $3, &@$, &@tSTAR), $5, &@$);
                    /*% ripper: mlhs_add_post!(mlhs_add_star!($:1, $:3), $:5) %*/
                    }
                | mlhs_head tSTAR
                    {
                        $$ = args_add_star(p, p3_from_sequence($1), NULL, &@$, &@tSTAR);
                    /*% ripper: mlhs_add_star!($:1, Qnil) %*/
                    }
                | mlhs_head tSTAR ',' mlhs_items(mlhs_item)
                    {
                        $$ = mlhs_add_post(p, args_add_star(p, p3_from_sequence($1), NULL, &@$, &@tSTAR), $4, &@$);
                    /*% ripper: mlhs_add_post!(mlhs_add_star!($:1, Qnil), $:4) %*/
                    }
                | tSTAR mlhs_node
                    {
                        $$ = args_add_star(p, p3_from_sequence(new_list(p, &@$)), $2, &@$, &@tSTAR);
                    /*% ripper: mlhs_add_star!(mlhs_new!, $:2) %*/
                    }
                | tSTAR mlhs_node ',' mlhs_items(mlhs_item)
                    {
                        $$ = mlhs_add_post(p, args_add_star(p, p3_from_sequence(new_list(p, &@$)), $2, &@$, &@tSTAR), $4, &@$);
                    /*% ripper: mlhs_add_post!(mlhs_add_star!(mlhs_new!, $:2), $:4) %*/
                    }
                | tSTAR
                    {
                        $$ = args_add_star(p, p3_from_sequence(new_list(p, &@$)), NULL, &@$, &@tSTAR);
                    /*% ripper: mlhs_add_star!(mlhs_new!, Qnil) %*/
                    }
                | tSTAR ',' mlhs_items(mlhs_item)
                    {
                        $$ = mlhs_add_post(p, args_add_star(p, p3_from_sequence(new_list(p, &@$)), NULL, &@$, &@tSTAR), $3, &@$);
                    /*% ripper: mlhs_add_post!(mlhs_add_star!(mlhs_new!, Qnil), $:3) %*/
                    }
                ;

mlhs_item	: mlhs_node
                | tLPAREN mlhs_inner rparen
                    {
                        $$ = new_mlhs_paren(p, $2, &@$, &@1, &@3);
                    /*% ripper: mlhs_paren!($:2) %*/
                    }
                ;

mlhs_head	: mlhs_item ','
                    {
                        $$ = new_list_with_item(p, $1);
                    $$->trailing_comma = @2;
                    /*% ripper: mlhs_add!(mlhs_new!, $:1) %*/
                    }
                | mlhs_head mlhs_item ','
                    {
                        $$ = list_append(p, $1, p3_from_node($2), &@$);
                        $$->trailing_comma = @3;
                    /*% ripper: mlhs_add!($:1, $:2) %*/
                    }
                ;


mlhs_node	: user_or_keyword_variable
                    {
                    /*% ripper: var_field!($:1) %*/
                        $$ = assignable(p, $1, &@$);
                    }
                | primary_value '[' opt_call_args rbracket
                    {
                        $$ = new_aref(p, P3_AREF_FIELD, $1, $3, &@$, &@2, &@4);
                    /*% ripper: aref_field!($:1, $:3) %*/
                    }
                | primary_value call_op ident_or_const
                    {
                        anddot_multiple_assignment_check(p, &@2, $2);
                        $$ = new_field(p, $1, $2, $3, &@$, &@2, &@3);
                    /*% ripper: field!($:1, $:2, $:3) %*/
                    }
                | primary_value tCOLON2 tIDENTIFIER
                    {
                        $$ = NEW_COLON2(P3_CONST_PATH_FIELD, $1, $3, &@$, &@2, &@3);
                    /*% ripper: const_path_field!($:1, $:3) %*/
                        $$ = const_decl(p, $$, &@$);
                    }
                | primary_value tCOLON2 tCONSTANT
                    {
                    /*% ripper: const_path_field!($:1, $:3) %*/
                        $$ = NEW_COLON2(P3_CONST_PATH_FIELD, $1, $3, &@$, &@2, &@3);
                        $$ = const_decl(p, $$, &@$);
                    }
                | tCOLON3 tCONSTANT
                    {
                    /*% ripper: top_const_field!($:2) %*/
                        $$ = NEW_COLON3(P3_TOP_CONST_FIELD, $2, &@$, &@1, &@2);
                        $$ = const_decl(p, $$, &@$);
                    }
                | backref
                    {
                        VALUE MAYBE_UNUSED(e) = parse3_backref_error(p, $1);
                        $$ = NULL;
                    /*% ripper[error]: assign_error!(?e, var_field!($:1)) %*/
                    }
                ;

lhs		: user_or_keyword_variable
                    {
                    /*% ripper: var_field!($:1) %*/
                        $$ = assignable(p, $1, &@$);
                    }
                | primary_value '[' opt_call_args rbracket
                    {
                        $$ = new_aref(p, P3_AREF_FIELD, $1, $3, &@$, &@2, &@4);
                    /*% ripper: aref_field!($:1, $:3) %*/
                    }
                | primary_value call_op ident_or_const
                    {
                        $$ = new_field(p, $1, $2, $3, &@$, &@2, &@3);
                    /*% ripper: field!($:1, $:2, $:3) %*/
                    }
                | primary_value tCOLON2 tIDENTIFIER
                    {
                        $$ = new_field(p, $1, $2, $3, &@$, &@2, &@3);
                    /*% ripper: field!($:1, $:2, $:3) %*/
                    }
                | primary_value tCOLON2 tCONSTANT
                    {
                    /*% ripper: const_path_field!($:1, $:3) %*/
                        $$ = NEW_COLON2(P3_CONST_PATH_FIELD, $1, $3, &@$, &@2, &@3);
                        $$ = const_decl(p, $$, &@$);
                    }
                | tCOLON3 tCONSTANT
                    {
                    /*% ripper: top_const_field!($:2) %*/
                        $$ = NEW_COLON3(P3_TOP_CONST_FIELD, $2, &@$, &@1, &@2);
                        $$ = const_decl(p, $$, &@$);
                    }
                | backref
                    {
                        VALUE MAYBE_UNUSED(e) = parse3_backref_error(p, $1);
                        $$ = NULL;
                    /*% ripper[error]: assign_error!(?e, var_field!($:1)) %*/
                    }
                ;

cname		: tIDENTIFIER
                    {
                        static const char mesg[] = "class/module name must be CONSTANT";
                    /*%%%*/
                        yyerror1(&@1, mesg);
                    /*% %*/
                    /*% ripper[error]: class_name_error!(ERR_MESG(), $:1) %*/
                    }
                | tCONSTANT
                ;

cpath		: tCOLON3 cname
                    {
                        $$ = NEW_COLON3(P3_TOP_CONST_REF, $2, &@$, &@1, &@2);
                    /*% ripper: top_const_ref!($:2) %*/
                    }
                | cname
                    {
                        $$ = NEW_CONST($1, &@$, &@1);
                    /*% ripper: const_ref!($:1) %*/
                    }
                | primary_value tCOLON2 cname
                    {
                        $$ = NEW_COLON2(P3_CONST_PATH_REF, $1, $3, &@$, &@2, &@3);
                    /*% ripper: const_path_ref!($:1, $:3) %*/
                    }
                ;

fname		: operation
                | op
                    {
                        SET_LEX_STATE(EXPR_ENDFN);
                        $$ = $1;
                    }
                | reswords
                ;

fitem		: fname
                    {
                        $$ = NEW_SYM($1, &@$, NULL, &@1);
                    /*% ripper: symbol_literal!($:1) %*/
                    }
                | symbol
                ;

undef_list	: fitem
                    {
                        $$ = p3_to_sequence(p3_values(p, 1, p3_from_node($1)));
                    /*% ripper: rb_ary_new3(1, $:1) %*/
                    }
                | undef_list ',' {SET_LEX_STATE(EXPR_FNAME|EXPR_FITEM);} fitem
                    {
                        $$ = p3_to_sequence(p3_sequence_push(p, p3_from_sequence($1), p3_from_node($4)));
                    /*% ripper: rb_ary_push($:1, $:4) %*/
                    }
                ;

op		: '|'		{ $$ = '|'; }
                | '^'		{ $$ = '^'; }
                | '&'		{ $$ = '&'; }
                | tCMP		{ $$ = tCMP; }
                | tEQ		{ $$ = tEQ; }
                | tEQQ		{ $$ = tEQQ; }
                | tMATCH	{ $$ = tMATCH; }
                | tNMATCH	{ $$ = tNMATCH; }
                | '>'		{ $$ = '>'; }
                | tGEQ		{ $$ = tGEQ; }
                | '<'		{ $$ = '<'; }
                | tLEQ		{ $$ = tLEQ; }
                | tNEQ		{ $$ = tNEQ; }
                | tLSHFT	{ $$ = tLSHFT; }
                | tRSHFT	{ $$ = tRSHFT; }
                | '+'		{ $$ = '+'; }
                | '-'		{ $$ = '-'; }
                | '*'		{ $$ = '*'; }
                | tSTAR		{ $$ = '*'; }
                | '/'		{ $$ = '/'; }
                | '%'		{ $$ = '%'; }
                | tPOW		{ $$ = tPOW; }
                | tDSTAR	{ $$ = tDSTAR; }
                | '!'		{ $$ = '!'; }
                | '~'		{ $$ = '~'; }
                | tUPLUS	{ $$ = tUPLUS; }
                | tUMINUS	{ $$ = tUMINUS; }
                | tAREF		{ $$ = tAREF; }
                | tASET		{ $$ = tASET; }
                | '`'		{ $$ = '`'; }
                ;

reswords	: keyword__LINE__ | keyword__FILE__ | keyword__ENCODING__
                | keyword_BEGIN | keyword_END
                | keyword_alias | keyword_and | keyword_begin
                | keyword_break | keyword_case | keyword_class | keyword_def
                | keyword_defined | keyword_do | keyword_else | keyword_elsif
                | keyword_end | keyword_ensure | keyword_false
                | keyword_for | keyword_in | keyword_module | keyword_next
                | keyword_nil | keyword_not | keyword_or | keyword_redo
                | keyword_rescue | keyword_retry | keyword_return | keyword_self
                | keyword_super | keyword_then | keyword_true | keyword_undef
                | keyword_when | keyword_yield | keyword_if | keyword_unless
                | keyword_while | keyword_until
                ;

arg		: asgn(arg_rhs)
                | op_asgn(arg_rhs)
                | range_expr(arg)
                | arg '+' arg
                    {
                        $$ = call_bin_op(p, $1, ('+'), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL('\'+\''), $:3) %*/
                    }
                | arg '-' arg
                    {
                        $$ = call_bin_op(p, $1, ('-'), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL('\'-\''), $:3) %*/
                    }
                | arg '*' arg
                    {
                        $$ = call_bin_op(p, $1, ('*'), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL('\'*\''), $:3) %*/
                    }
                | arg '/' arg
                    {
                        $$ = call_bin_op(p, $1, ('/'), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL('\'/\''), $:3) %*/
                    }
                | arg '%' arg
                    {
                        $$ = call_bin_op(p, $1, ('%'), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL('\'%\''), $:3) %*/
                    }
                | arg tPOW arg
                    {
                        $$ = call_bin_op(p, $1, (idPow), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL(idPow), $:3) %*/
                    }
                | tUMINUS_NUM simple_numeric tPOW arg
                    {
                        $$ = call_uni_op(p, idUMinus, call_bin_op(p, $2, idPow, $4, &@3, &@$), &@$, &@1, NULL, NULL);
                    /*% ripper: unary!(ID2VAL(idUMinus), binary!($:2, ID2VAL(idPow), $:4)) %*/
                    }
                | tUPLUS arg
                    {
                        $$ = call_uni_op(p, idUPlus, $2, &@$, &@1, NULL, NULL);
                    /*% ripper: unary!(ID2VAL(idUPlus), $:2) %*/
                    }
                | tUMINUS arg
                    {
                        $$ = call_uni_op(p, idUMinus, $2, &@$, &@1, NULL, NULL);
                    /*% ripper: unary!(ID2VAL(idUMinus), $:2) %*/
                    }
                | arg '|' arg
                    {
                        $$ = call_bin_op(p, $1, ('|'), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL('\'|\''), $:3) %*/
                    }
                | arg '^' arg
                    {
                        $$ = call_bin_op(p, $1, ('^'), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL('\'^\''), $:3) %*/
                    }
                | arg '&' arg
                    {
                        $$ = call_bin_op(p, $1, ('&'), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL('\'&\''), $:3) %*/
                    }
                | arg tCMP arg
                    {
                        $$ = call_bin_op(p, $1, (idCmp), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL(idCmp), $:3) %*/
                    }
                | rel_expr   %prec tCMP
                | arg tEQ arg
                    {
                        $$ = call_bin_op(p, $1, (idEq), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL(idEq), $:3) %*/
                    }
                | arg tEQQ arg
                    {
                        $$ = call_bin_op(p, $1, (idEqq), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL(idEqq), $:3) %*/
                    }
                | arg tNEQ arg
                    {
                        $$ = call_bin_op(p, $1, (idNeq), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL(idNeq), $:3) %*/
                    }
                | arg tMATCH arg
                    {
                        $$ = match_op(p, $1, $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL(idEqTilde), $:3) %*/
                    }
                | arg tNMATCH arg
                    {
                        $$ = call_bin_op(p, $1, (idNeqTilde), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL(idNeqTilde), $:3) %*/
                    }
                | '!' arg
                    {
                        $$ = call_uni_op(p, '!', method_cond(p, $2), &@$, &@1, NULL, NULL);
                    /*% ripper: unary!(ID2VAL('\'!\''), $:2) %*/
                    }
                | '~' arg
                    {
                        $$ = call_uni_op(p, '~', $2, &@$, &@1, NULL, NULL);
                    /*% ripper: unary!(ID2VAL('\'~\''), $:2) %*/
                    }
                | arg tLSHFT arg
                    {
                        $$ = call_bin_op(p, $1, (idLTLT), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL(idLTLT), $:3) %*/
                    }
                | arg tRSHFT arg
                    {
                        $$ = call_bin_op(p, $1, (idGTGT), $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL(idGTGT), $:3) %*/
                    }
                | arg tANDOP arg
                    {
                        $$ = logop(p, idANDOP, $1, $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL(idANDOP), $:3) %*/
                    }
                | arg tOROP arg
                    {
                        $$ = logop(p, idOROP, $1, $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL(idOROP), $:3) %*/
                    }
                | keyword_defined '\n'? begin_defined arg
                    {
                        p->ctxt.in_defined = $3.in_defined;
                        $$ = new_defined(p, $4, &@$, &@1, NULL, NULL);
                        p->ctxt.has_trailing_semicolon = $3.has_trailing_semicolon;
                    /*% ripper: defined!($:4) %*/
                    }
                | def_endless_method(endless_arg)
                | ternary
                | primary
                ;

ternary		: arg '?' arg '\n'? ':' arg
                    {
                        value_expr(p, $1);
                        $$ = new_if(p, P3_IFOP, $1, $3, $6, &@$, NULL, &@2, &@5);
                    /*% ripper: ifop!($:1, $:3, $:6) %*/
                    }
                ;

endless_arg	: arg %prec modifier_rescue
                | endless_arg modifier_rescue after_rescue arg
                    {
                        p->ctxt.in_rescue = $3.in_rescue;
                        $$ = new_rescue_mod(p, $1, $4, &@$, &@2);
                    /*% ripper: rescue_mod!($:1, $:4) %*/
                    }
                | keyword_not '\n'? endless_arg
                    {
                        $$ = call_uni_op(p, idNOT, method_cond(p, $3), &@$, &@1, NULL, NULL);
                    /*% ripper: unary!(ID2VAL(idNOT), $:3) %*/
                    }
                ;

relop		: '>'  {$$ = '>';}
                | '<'  {$$ = '<';}
                | tGEQ {$$ = idGE;}
                | tLEQ {$$ = idLE;}
                ;

rel_expr	: arg relop arg   %prec '>'
                    {
                        $$ = call_bin_op(p, $1, $2, $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL($2), $:3) %*/
                    }
                | rel_expr relop arg   %prec '>'
                    {
                        rb_warning1("comparison '%s' after comparison", WARN_ID($2));
                        $$ = call_bin_op(p, $1, $2, $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL($2), $:3) %*/
                    }
                ;

lex_ctxt	: none
                    {
                        $$ = p->ctxt;
                    }
                ;

begin_defined	: lex_ctxt
                    {
                        p->ctxt.in_defined = 1;
                        $$ = $1;
                    }
                ;

after_rescue	: lex_ctxt
                    {
                        p->ctxt.in_rescue = after_rescue;
                        $$ = $1;
                    }
                ;

arg_value	: value_expr(arg)
                ;

aref_args	: none
                | args trailer
                | args ',' assocs trailer
                    {
                        $$ = list_append(p, $1, p3_from_node(new_hash(p, P3_BARE_ASSOC_HASH, $3, &@$, NULL, NULL)), &@$);
                    /*% ripper: args_add!($:1, bare_assoc_hash!($:3)) %*/
                    }
                | assocs trailer
                    {
                        $$ = new_list_with_item(p, new_hash(p, P3_BARE_ASSOC_HASH, $1, &@$, NULL, NULL));
                    /*% ripper: args_add!(args_new!, bare_assoc_hash!($:1)) %*/
                    }
                ;

arg_rhs 	: arg   %prec tOP_ASGN
                    {
                        value_expr(p, $1);
                        $$ = $1;
                    }
                | arg modifier_rescue after_rescue arg
                    {
                        p->ctxt.in_rescue = $3.in_rescue;
                        value_expr(p, $1);
                        $$ = new_rescue_mod(p, $1, $4, &@$, &@2);
                    /*% ripper: rescue_mod!($:1, $:4) %*/
                    }
                ;

paren_args	: '(' opt_call_args rparen
                    {
                        $$ = arg_paren(p, p3_from_sequence($2), &@$, &@1, &@rparen);
                    /*% ripper: arg_paren!($:2) %*/
                    }
                | '(' args ',' args_forward rparen
                    {
                        check_forwarding_args(p);

                        $$ = arg_paren(p, p3_from_sequence(list_append(p, $2, p3_from_node($4), &@$)), &@$, &@1, &@rparen);
                        /*% ripper: arg_paren!(args_add!($:2, $:4)) %*/
                    }
                | '(' args_forward rparen
                    {
                        check_forwarding_args(p);

                        $$ = arg_paren(p, p3_from_node($2), &@$, &@1, &@rparen);
                        /*% ripper: arg_paren!($:2) %*/
                    }
                ;

opt_paren_args	: none
                | paren_args
                    {

                    }
                ;

opt_call_args	: none
                | call_args
                | args ','
                | args ',' assocs ','
                    {
                        $$ = list_append(p, $1, p3_from_node(new_hash(p, P3_BARE_ASSOC_HASH, $3, &@$, NULL, NULL)), &@$);
                    /*% ripper: args_add!($:1, bare_assoc_hash!($:3)) %*/
                    }
                | assocs ','
                    {
                        $$ = new_list_with_item(p, new_hash(p, P3_BARE_ASSOC_HASH, $1, &@$, NULL, NULL));
                    /*% ripper: args_add!(args_new!, bare_assoc_hash!($:1)) %*/
                    }
                ;

call_args	: value_expr(command)
                    {
                        $$ = new_list_with_item(p, $1);
                    /*% ripper: args_add!(args_new!, $:1) %*/
                    }
                | def_endless_method(endless_command)
                    {
                        $$ = new_list_with_item(p, $1);
                    /*% ripper: args_add!(args_new!, $:1) %*/
                    }
                | args opt_block_arg
                    {
                        $$ = args_add_block(p, $1, $2, &@$);
                    /*% ripper: args_add_block!($:1, $:2) %*/
                    }
                | assocs opt_block_arg
                    {
                        $$ = new_list_with_item(p, new_hash(p, P3_BARE_ASSOC_HASH, $1, &@$, NULL, NULL));
                        $$ = args_add_block(p, $$, $2, &@$);
                    /*% ripper: args_add_block!(args_add!(args_new!, bare_assoc_hash!($:1)), $:2) %*/
                    }
                | args ',' assocs opt_block_arg
                    {
                        $$ = list_append(p, $1, p3_from_node(new_hash(p, P3_BARE_ASSOC_HASH, $3, &@$, NULL, NULL)), &@$);
                        $$ = args_add_block(p, $$, $4, &@$);
                    /*% ripper: args_add_block!(args_add!($:1, bare_assoc_hash!($:3)), $:4) %*/
                    }
                | block_arg
                    {
                        $$ = args_add_block(p, new_list(p, &@$), $1, &@$);
                    /*% ripper: args_add_block!(args_new!, $:1) %*/
                    }
                ;

command_args	:   {
                        /* If call_args starts with a open paren '(' or '[',
                         * look-ahead reading of the letters calls CMDARG_PUSH(0),
                         * but the push must be done after CMDARG_PUSH(1).
                         * So this code makes them consistent by first cancelling
                         * the premature CMDARG_PUSH(0), doing CMDARG_PUSH(1),
                         * and finally redoing CMDARG_PUSH(0).
                         */
                        int lookahead = 0;
                        switch (yychar) {
                          case '(': case tLPAREN: case tLPAREN_ARG: case '[': case tLBRACK:
                            lookahead = 1;
                        }
                        if (lookahead) CMDARG_POP();
                        CMDARG_PUSH(1);
                        if (lookahead) CMDARG_PUSH(0);
                    }
                  call_args
                    {
                        /* call_args can be followed by tLBRACE_ARG (that does CMDARG_PUSH(0) in the lexer)
                         * but the push must be done after CMDARG_POP() in the parser.
                         * So this code does CMDARG_POP() to pop 0 pushed by tLBRACE_ARG,
                         * CMDARG_POP() to pop 1 pushed by command_args,
                         * and CMDARG_PUSH(0) to restore back the flag set by tLBRACE_ARG.
                         */
                        int lookahead = 0;
                        switch (yychar) {
                          case tLBRACE_ARG:
                            lookahead = 1;
                        }
                        if (lookahead) CMDARG_POP();
                        CMDARG_POP();
                        if (lookahead) CMDARG_PUSH(0);
                        $$ = $2;
                    /*% ripper: $:2 %*/
                    }
                ;

block_arg	: tAMPER arg_value
                    {
                        $$ = NEW_BLOCK_PASS($2, &@$, &@1);
                    /*% ripper: $:2 %*/
                    }
                | tAMPER
                    {
                        forwarding_arg_check(p, idFWD_BLOCK, idFWD_ALL, "block");
                        $$ = NEW_BLOCK_PASS(NULL, &@$, &@1);
                    /*% ripper: Qnil %*/
                    }
                ;

opt_block_arg	: ',' block_arg
                    {
                        $$ = $2;
                    /*% ripper: $:2 %*/
                    }
                | none
                    {
                        $$ = NULL;
                    /*% ripper: Qfalse %*/
                    }
                ;

/* value */
args		: arg_value
                    {
                        $$ = new_list_with_item(p, $arg_value);
                    /*% ripper: args_add!(args_new!, $:arg_value) %*/
                    }
                | arg_splat
                    {
                        $$ = new_list_with_item(p, $arg_splat);
                    /*% ripper: args_add_star!(args_new!, $:arg_splat) %*/
                    }
                | args[non_last_args] ',' arg_value
                    {
                        $$ = list_append(p, $non_last_args, p3_from_node($arg_value), &@$);
                    /*% ripper: args_add!($:non_last_args, $:arg_value) %*/
                    }
                | args[non_last_args] ',' arg_splat
                    {
                        $$ = list_append(p, $non_last_args, p3_from_node($arg_splat), &@$);
                    /*% ripper: args_add_star!($:non_last_args, $:arg_splat) %*/
                    }
                ;

/* value */
arg_splat	: tSTAR arg_value
                    {
                        $$ = NEW_SPLAT($arg_value, &@$, &@tSTAR);
                    /*% ripper: $:arg_value %*/
                    }
                | tSTAR /* none */
                    {
                        forwarding_arg_check(p, idFWD_REST, idFWD_ALL, "rest");
                        $$ = NEW_SPLAT(NULL, &@$, &@tSTAR);
                    /*% ripper: Qnil %*/
                    }
                ;

/* value */
mrhs_arg	: mrhs
                    {
                        $$ = p3_from_sequence($1);

                    }
                | arg_value
                    {
                        $$ = p3_from_node($1);

                    }
                ;

/* value */
mrhs		: args ',' arg_value
                    {
                        $$ = list_append(p, new_mrhs(p, $args, &@$), p3_from_node($arg_value), &@$);
                    /*% ripper: mrhs_add!(mrhs_new_from_args!($:args), $:arg_value) %*/
                    }
                | args ',' tSTAR arg_value
                    {
                        $$ = args_add_star(p, p3_from_sequence(new_mrhs(p, $args, &@$)), $arg_value, &@$, &@tSTAR);
                    /*% ripper: mrhs_add_star!(mrhs_new_from_args!($:args), $:arg_value) %*/
                    }
                | tSTAR arg_value
                    {
                        $$ = args_add_star(p, p3_from_sequence(new_list(p, &@$)), $arg_value, &@$, &@tSTAR);
                    /*% ripper: mrhs_add_star!(mrhs_new!, $:arg_value) %*/
                    }
                ;

%rule %inline inline_primary
                : literal
                | strings
                | xstring
                | regexp
                | words
                | qwords
                | symbols
                | qsymbols
                ;

primary		: inline_primary
            | var_ref
            | backref
            | tFID[fid]
                {
                    $$ = &NEW_FCALL($fid, &@$)->base;
                /*% ripper: method_add_arg!(fcall!($:fid), args_new!) %*/
                }
            | k_begin[kw]
                {
                    CMDARG_PUSH(0);
                }
              bodystmt[body]
              k_end[k_end]
                {
                    CMDARG_POP();
                    $$ = NEW_BEGIN($body, &@$, &@kw, &@k_end);
                /*% ripper: begin!($:body) %*/
                }
            | tLPAREN_ARG compstmt(stmts)[body] {SET_LEX_STATE(EXPR_ENDARG);} ')'
                {
                    $$ = new_paren(p, $body, &@$, &@1, &@4, true);
                /*% ripper: paren!($:body) %*/
                }
            | tLPAREN compstmt(stmts)[body] ')'
                {
                    $$ = new_paren(p, $body, &@$, &@1, &@3, false);
                /*% ripper: paren!($:body) %*/
                }
            | primary_value[recv] tCOLON2[op] tCONSTANT[name]
                {
                    $$ = NEW_COLON2(P3_CONST_PATH_REF, $recv, $name, &@$, &@2, &@name);
                /*% ripper: const_path_ref!($:recv, $:name) %*/
                }
            | tCOLON3[top] tCONSTANT[name]
                {
                    $$ = NEW_COLON3(P3_TOP_CONST_REF, $name, &@$, &@1, &@name);
                /*% ripper: top_const_ref!($:name) %*/
                }
            | tLBRACK aref_args[args] ']'
                {
                    $$ = new_array(p, $args, &@$, &@1, &@3);
                /*% ripper: array!($:args) %*/
                }
            | tLBRACE assoc_list[list] '}'
                {
                    $$ = new_hash(p, P3_HASH, $list, &@$, &@1, &@3);
                /*% ripper: hash!($:list) %*/
                }
            | k_return[kw]
                {
                    $$ = NEW_RETURN(NULL, &@$, &@kw);
                /*% ripper: return0! %*/
                }
            | k_yield[kw] '('[lpar] call_args[args] rparen[rpar]
                {
                    $$ = NEW_YIELD(arg_paren(p, p3_from_sequence($args), &@$, &@lpar, &@rpar), &@$, &@kw);
                /*% ripper: yield!(paren!($:args)) %*/
                }
            | k_yield[kw] '('[lpar] rparen[rpar]
                {
                    $$ = NEW_YIELD(arg_paren(p, p3_from_sequence(new_list(p, &@$)), &@$, &@lpar, &@rpar), &@$, &@kw);
                /*% ripper: yield!(paren!(args_new!)) %*/
                }
            | k_yield[kw]
                {
                    $$ = NEW_YIELD(NULL, &@$, &@kw);
                /*% ripper: yield0! %*/
                }
            | keyword_defined[kw] '\n'? '(' begin_defined[ctxt] expr[arg] rparen
                {
                    p->ctxt.in_defined = $ctxt.in_defined;
                    $$ = new_defined(p, $arg, &@$, &@kw, &@3, &@rparen);
                    p->ctxt.has_trailing_semicolon = $ctxt.has_trailing_semicolon;
                /*% ripper: defined!($:arg) %*/
                }
            | keyword_not[kw] '(' expr[arg] rparen
                {
                    $$ = call_uni_op(p, idNOT, method_cond(p, $arg), &@$, &@kw, &@2, &@rparen);
                /*% ripper: unary!(ID2VAL(idNOT), $:arg) %*/
                }
            | keyword_not[kw] '('[lpar] rparen
                {
                    $$ = call_uni_op(p, idNOT, method_cond(p, NULL), &@$, &@kw, &@2, &@rparen);
                /*% ripper: unary!(ID2VAL(idNOT), Qnil) %*/
                }
            | fcall[call] brace_block[block]
                {
                    $$ = method_add_block(p, &$call->base, $block, &@$);
                /*% ripper: method_add_block!(method_add_arg!(fcall!($:call), args_new!), $:block) %*/
                }
            | method_call
            | method_call[call] brace_block[block]
                {
                    block_dup_check(p, $call, $block);
                    $$ = method_add_block(p, $call, $block, &@$);
                /*% ripper: method_add_block!($:call, $:block) %*/
                }
            | lambda
            | k_if[kw] expr_value[cond] then[then]
              compstmt(stmts)[body]
              if_tail[tail]
              k_end[k_end]
                {
                    p3_conditional_end($tail, @k_end);
                    $$ = new_if(p, P3_IF, $cond, $body, $tail, &@$, &@kw, THEN_LOC($then, &@then), &@k_end);
                /*% ripper: if!($:cond, $:body, $:tail) %*/
                }
            | k_unless[kw] expr_value[cond] then[then]
              compstmt(stmts)[body]
              opt_else[tail]
              k_end[k_end]
                {
                    p3_conditional_end($tail, @k_end);
                    $$ = new_unless(p, P3_UNLESS, $cond, $body, $tail, &@$, &@kw, THEN_LOC($then, &@then), &@k_end);
                /*% ripper: unless!($:cond, $:body, $:tail) %*/
                }
            | k_while[kw] expr_value_do[cond]
              compstmt(stmts)[body]
              k_end[k_end]
                {
                    restore_block_exit(p, $kw);
                    $$ = NEW_WHILE(P3_WHILE, cond(p, $cond), $body, &@$, &@kw, &@cond, &@k_end);
                /*% ripper: while!($:cond, $:body) %*/
                }
            | k_until[kw] expr_value_do[cond]
              compstmt(stmts)[body]
              k_end[k_end]
                {
                    restore_block_exit(p, $kw);
                    $$ = NEW_UNTIL(P3_UNTIL, cond(p, $cond), $body, &@$, &@kw, &@cond, &@k_end);
                /*% ripper: until!($:cond, $:body) %*/
                }
            | k_case[k_case] expr_value[expr] terms?
                {
                    $$ = push_case_labels(p, CHECK_LITERAL_WHEN);
                }[labels]<labels>
              case_body[body]
              k_end[k_end]
                {
                    pop_case_labels(p, $labels);
                    $$ = NEW_CASE($expr, $body, &@$, &@k_case, &@k_end);
                /*% ripper: case!($:expr, $:body) %*/
                }
            | k_case[k_case] terms?
                {
                    $$ = push_case_labels(p, 0);
                }[labels]<labels>
              case_body[body]
              k_end[k_end]
                {
                    pop_case_labels(p, $labels);
                    $$ = NEW_CASE2($body, &@$, &@k_case, &@k_end);
                /*% ripper: case!(Qnil, $:body) %*/
                }
            | k_case[k_case] expr_value[expr] terms?
              p_case_body[body]
              k_end[k_end]
                {
                    $$ = NEW_CASE3($expr, $body, &@$, &@k_case, &@k_end);
                /*% ripper: case!($:expr, $:body) %*/
                }
            | k_for[k_for] for_var[for_var] keyword_in[keyword_in]
              {COND_PUSH(1);} expr_value[expr_value] do[do] {COND_POP();}
              compstmt(stmts)[compstmt]
              k_end[k_end]
                {
                    restore_block_exit(p, $k_for);
                    YYLTYPE do_keyword_loc = $do == keyword_do_cond ? @do : NULL_LOC;
                    $$ = NEW_FOR($for_var, $expr_value, $compstmt, &@$, &@k_for, &@for_var, &@keyword_in, &do_keyword_loc, &@k_end);
                /*% ripper: for!($:for_var, $:expr_value, $:compstmt) %*/
                }
            | k_class cpath superclass
                {
                    begin_definition("class", &@k_class, &@cpath);
                }
              bodystmt
              k_end
                {
                    YYLTYPE inheritance_operator_loc = NULL_LOC;
                    if ($superclass) {
                        inheritance_operator_loc = @superclass;
                        inheritance_operator_loc.length = 1;
                    }
                    $$ = NEW_CLASS($cpath, $bodystmt, $superclass, &@$, &@k_class, &inheritance_operator_loc, &@k_end);
                /*% ripper: class!($:cpath, $:superclass, $:bodystmt) %*/
                    local_pop(p);
                    p->ctxt.in_class = $k_class.in_class;
                    p->ctxt.cant_return = $k_class.cant_return;
                    p->ctxt.shareable_constant_value = $k_class.shareable_constant_value;
                    p->ctxt.in_rescue = $k_class.in_rescue;
                }
            | k_class tLSHFT {p->ctxt = $k_class;} expr_value
                {
                    p->ctxt.in_rescue = before_rescue;
                    begin_definition("", &@k_class, &@tLSHFT);
                }
              term
              bodystmt
              k_end
                {
                    $$ = NEW_SCLASS($expr_value, $bodystmt, &@$, &@k_class, &@tLSHFT, &@k_end);
                /*% ripper: sclass!($:expr_value, $:bodystmt) %*/
                    local_pop(p);
                    p->ctxt.in_def = $k_class.in_def;
                    p->ctxt.in_class = $k_class.in_class;
                    p->ctxt.cant_return = $k_class.cant_return;
                    p->ctxt.shareable_constant_value = $k_class.shareable_constant_value;
                    p->ctxt.in_rescue = $k_class.in_rescue;
                }
            | k_module cpath
                {
                    begin_definition("module", &@k_module, &@cpath);
                }
              bodystmt
              k_end
                {
                    $$ = NEW_MODULE($cpath, $bodystmt, &@$, &@k_module, &@k_end);
                /*% ripper: module!($:cpath, $:bodystmt) %*/
                    local_pop(p);
                    p->ctxt.in_class = $k_module.in_class;
                    p->ctxt.cant_return = $k_module.cant_return;
                    p->ctxt.shareable_constant_value = $k_module.shareable_constant_value;
                    p->ctxt.in_rescue = $k_module.in_rescue;
                }
            | defn_head[head]
              f_arglist[args]
                {
                    push_end_expect_token_locations(p, @head.start);
                }
              bodystmt
              k_end
                {
                    restore_defun(p, $head);
                    $$ = NEW_DEFN($head, $args, $bodystmt, false, &@$, &@k_end);
                /*% ripper: def!($:head, $:args, $:bodystmt) %*/
                    local_pop(p);
                }
            | defs_head[head]
              f_arglist[args]
                {
                    push_end_expect_token_locations(p, @head.start);
                }
              bodystmt
              k_end
                {
                    restore_defun(p, $head);
                    $$ = NEW_DEFS($head, $args, $bodystmt, false, &@$, &@k_end);
                /*% ripper: defs!(*$:head[0..2], $:args, $:bodystmt) %*/
                    local_pop(p);
                }
            | keyword_break[kw]
                {
                    $$ = add_block_exit(p, NEW_BREAK(new_list(p, &@$), &@$, &@kw), &@$);
                /*% ripper: break!(args_new!) %*/
                }
            | keyword_next[kw]
                {
                    $$ = add_block_exit(p, NEW_NEXT(new_list(p, &@$), &@$, &@kw), &@$);
                /*% ripper: next!(args_new!) %*/
                }
            | keyword_redo[kw]
                {
                    $$ = add_block_exit(p, NEW_REDO(&@$), &@$);
                /*% ripper: redo! %*/
                }
            | keyword_retry[kw]
                {
                    if (!p->ctxt.in_defined) {
                        switch (p->ctxt.in_rescue) {
                          case before_rescue: exit_error(p, &@kw, "Invalid retry without rescue"); break;
                          case after_rescue: /* ok */ break;
                          case after_else: exit_error(p, &@kw, "Invalid retry after else"); break;
                          case after_ensure: exit_error(p, &@kw, "Invalid retry after ensure"); break;
                        }
                    }
                    $$ = NEW_RETRY(&@$);
                /*% ripper: retry! %*/
                }
            ;

primary_value	: value_expr(primary)
                ;

k_begin		: keyword_begin
                    {
                        token_info_push(p, "begin", &@$);
                        push_end_expect_token_locations(p, @1.start);
                    }
                ;

k_if		: keyword_if
                    {
                        WARN_EOL("if");
                        token_info_push(p, "if", &@$);
                        if (p->token_info && p->token_info->nonspc &&
                            p->token_info->next && !strcmp(p->token_info->next->token, "else")) {
                            const char *tok = p->lex.ptok - rb_strlen_lit("if");
                            const char *beg = p->lex.pbeg + p->token_info->next->beg.column;
                            beg += rb_strlen_lit("else");
                            while (beg < tok && ISSPACE(*beg)) beg++;
                            if (beg == tok) {
                                p->token_info->nonspc = 0;
                            }
                        }
                        push_end_expect_token_locations(p, @1.start);
                    }
                ;

k_unless	: keyword_unless
                    {
                        token_info_push(p, "unless", &@$);
                        push_end_expect_token_locations(p, @1.start);
                    }
                ;

k_while		: keyword_while[kw] allow_exits
                    {
                        $$ = $allow_exits;
                        token_info_push(p, "while", &@$);
                        push_end_expect_token_locations(p, @kw.start);
                    }
                ;

k_until		: keyword_until[kw] allow_exits
                    {
                        $$ = $allow_exits;
                        token_info_push(p, "until", &@$);
                        push_end_expect_token_locations(p, @kw.start);
                    }
                ;

k_case		: keyword_case
                    {
                        token_info_push(p, "case", &@$);
                        push_end_expect_token_locations(p, @1.start);
                    }
                ;

k_for		: keyword_for[kw] allow_exits
                    {
                        $$ = $allow_exits;
                        token_info_push(p, "for", &@$);
                        push_end_expect_token_locations(p, @kw.start);
                    }
                ;

k_class		: keyword_class
                    {
                        token_info_push(p, "class", &@$);
                        $$ = p->ctxt;
                        p->ctxt.in_rescue = before_rescue;
                        push_end_expect_token_locations(p, @1.start);
                    }
                ;

k_module	: keyword_module
                    {
                        token_info_push(p, "module", &@$);
                        $$ = p->ctxt;
                        p->ctxt.in_rescue = before_rescue;
                        push_end_expect_token_locations(p, @1.start);
                    }
                ;

k_def		: keyword_def
                    {
                        token_info_push(p, "def", &@$);
                        $$ = p->ctxt;
                        p->ctxt.in_argdef = 1;
                    }
                ;

k_do		: keyword_do
                    {
                        token_info_push(p, "do", &@$);
                        push_end_expect_token_locations(p, @1.start);
                    }
                ;

k_do_block	: keyword_do_block
                    {
                        token_info_push(p, "do", &@$);
                        push_end_expect_token_locations(p, @1.start);
                    }
                ;

k_rescue	: keyword_rescue
                    {
                        token_info_warn(p, "rescue", p->token_info, 1, &@$);
                        $$ = p->ctxt;
                        p->ctxt.in_rescue = after_rescue;
                    }
                ;

k_ensure	: keyword_ensure
                    {
                        token_info_warn(p, "ensure", p->token_info, 1, &@$);
                        $$ = p->ctxt;
                    }
                ;

k_when		: keyword_when
                    {
                        token_info_warn(p, "when", p->token_info, 0, &@$);
                    }
                ;

k_else		: keyword_else
                    {
                        token_info *ptinfo_beg = p->token_info;
                        int same = ptinfo_beg && strcmp(ptinfo_beg->token, "case") != 0;
                        token_info_warn(p, "else", p->token_info, same, &@$);
                        if (same) {
                            token_info e;
                            e.next = ptinfo_beg->next;
                            e.token = "else";
                            token_info_setup(p, &e, p->lex.pbeg, &@$);
                            if (!e.nonspc) *ptinfo_beg = e;
                        }
                    }
                ;

k_elsif 	: keyword_elsif
                    {
                        WARN_EOL("elsif");
                        token_info_warn(p, "elsif", p->token_info, 1, &@$);
                    }
                ;

k_end		: keyword_end
                    {
                        token_info_pop(p, "end", &@$);
                        pop_end_expect_token_locations(p);
                    }
                | tDUMNY_END
                    {

                    }
                ;

k_return	: keyword_return
                    {
                        if (p->ctxt.cant_return && !dyna_in_block(p))
                            exit_error(p, &@1, "Invalid return in class/module body");
                    }
                ;

k_return_arg	: k_return
                    {
                        CMDARG_PUSH(0);
                    }
                ;

k_break_arg	: keyword_break
                    {
                        CMDARG_PUSH(0);
                    }
                ;

k_next_arg	: keyword_next
                    {
                        CMDARG_PUSH(0);
                    }
                ;

k_yield 	: keyword_yield
                    {
                        if (!p->ctxt.in_defined && !p->ctxt.in_def && !ifdef_ripper(0, p->prism->options->scopes_count))
                            exit_error(p, &@1, "Invalid yield");
                    }
                ;

then		: term
                | keyword_then { $$ = keyword_then; }
                | term keyword_then { $$ = keyword_then; @$ = @2; }
                ;

do		: term
                | keyword_do_cond { $$ = keyword_do_cond; }
                ;

if_tail		: opt_else
                | k_elsif expr_value then
                  compstmt(stmts)
                  if_tail
                    {
                        $$ = new_if(p, P3_ELSIF, $2, $4, $5, &@$, &@1, THEN_LOC($3, &@3), NULL);
                    /*% ripper: elsif!($:2, $:4, $:5) %*/
                    }
                ;

opt_else	: none
                | k_else compstmt(stmts)
                    {
                        $$ = new_else(p, $2, &@$, &@1);
                    /*% ripper: else!($:2) %*/
                    }
                ;

for_var		: lhs
                    {
                        $$ = p3_from_node($1);

                    }
                | mlhs
                    {
                        $$ = $1;

                    }
                ;

f_marg		: f_norm_arg
                    {
                        arg_var(p, $1);
                        $$ = new_required_arg(p, $1, &@1);
                    }
                | tLPAREN f_margs rparen
                    {
                        $$ = new_mlhs_paren(p, p3_from_sequence($2), &@$, &@1, &@3);
                    /*% ripper: mlhs_paren!($:2) %*/
                    }
                ;


f_margs		: mlhs_items(f_marg)
                    {
                        $$ = $1;
                    /*% ripper: $:1 %*/
                    }
                | mlhs_items(f_marg) ',' f_rest_marg
                    {
                        $$ = list_append(p, $1, p3_from_node($3), &@$);
                    /*% ripper: mlhs_add_star!($:1, $:3) %*/
                    }
                | mlhs_items(f_marg) ',' f_rest_marg ',' mlhs_items(f_marg)
                    {
                        $$ = mlhs_add_post(p, list_append(p, $1, p3_from_node($3), &@$), $5, &@$);
                    /*% ripper: mlhs_add_post!(mlhs_add_star!($:1, $:3), $:5) %*/
                    }
                | f_rest_marg
                    {
                        $$ = new_list_with_item(p, $1);
                    /*% ripper: mlhs_add_star!(mlhs_new!, $:1) %*/
                    }
                | f_rest_marg ',' mlhs_items(f_marg)
                    {
                        $$ = mlhs_add_post(p, new_list_with_item(p, $1), $3, &@$);
                    /*% ripper: mlhs_add_post!(mlhs_add_star!(mlhs_new!, $:1), $:3) %*/
                    }
                ;

f_rest_marg	: tSTAR f_norm_arg
                    {
                    /*% ripper: $:2 %*/
                        arg_var(p, $2);
                        $$ = NEW_SPLAT(new_required_arg(p, $2, &@2), &@$, &@1);
                    }
                | tSTAR
                    {
                        $$ = NEW_SPLAT(NULL, &@$, &@1);
                    /*% ripper: Qnil %*/
                    }
                ;

f_any_kwrest	: f_kwrest
                    {
                        $$ = $1;

                    }
                | f_no_kwarg
                    {
                        $$ = $1;
                    /*% ripper: ID2VAL(idNil) %*/
                    }
                ;

f_eq		: {p->ctxt.in_argdef = 0;} '=' { @$ = @2; };

block_args_tail	: args_tail_basic(primary_value, none)
                ;

excessed_comma	: ','
                    {
                        $$ = new_implicit_rest(p, &@$);
                    /*% ripper: excessed_comma! %*/
                    }
                ;

block_param	: args-list(primary_value, opt_args_tail(block_args_tail, none))
                | f_arg[pre] excessed_comma
                    {
                        $$ = new_args(p, $pre, NULL, $excessed_comma, NULL, NULL, &@$);
                    /*% ripper: params!($:pre, Qnil, $:excessed_comma, Qnil, Qnil, Qnil, Qnil) %*/
                    }
                | f_arg[pre] opt_args_tail(block_args_tail, none)[tail]
                    {
                        $$ = new_args(p, $pre, NULL, NULL, NULL, $tail, &@$);
                    /*% ripper: params!($:pre, Qnil, Qnil, Qnil, *$:tail[0..2]) %*/
                    }
                | tail-only-args(block_args_tail)
                ;

opt_block_param_def	: none
                    | block_param_def
                        {
                            p->command_start = TRUE;
                        }
                    ;

block_param_def	: '|' opt_block_param opt_bv_decl '|'
                    {
                        p->max_numparam = ORDINAL_PARAM;
                        p->ctxt.in_argdef = 0;

                        $$ = new_block_parameters(p, $2, $3, &@$, &@1, &@4);
                    /*% ripper: block_var!($:2, $:3) %*/
                    }
                ;

opt_block_param	: /* none */
                    {
                        $$ = new_args(p, NULL, NULL, NULL, NULL, NULL, &@$);
                    /*% ripper: params!(Qnil,Qnil,Qnil,Qnil,Qnil,Qnil,Qnil) %*/
                    }
                | block_param
                ;

opt_bv_decl	: '\n'?
                    {
                        $$ = 0;
                    /*% ripper: Qfalse %*/
                    }
                | '\n'? ';' bv_decls '\n'?
                    {
                        $$ = $3;
                    /*% ripper: $:3 %*/
                    }
                ;

bv_decls	: bvar
                    {
                        $$ = p3_to_sequence(p3_values(p, 1, p3_from_node(new_block_local(p, $1, &@1))));
                    /*% ripper[brace]: rb_ary_new3(1, $:1) %*/
                    }
                | bv_decls ',' bvar
                    {
                        $$ = p3_to_sequence(p3_sequence_push(p, p3_from_sequence($1), p3_from_node(new_block_local(p, $3, &@3))));
                    /*% ripper[brace]: rb_ary_push($:1, $:3) %*/
                    }
                ;

bvar		: tIDENTIFIER
                    {
                        new_bv(p, $1);
                        $$ = $1;
                    /*% ripper: $:1 %*/
                    }
                | f_bad_arg
                ;

max_numparam	:   {
                        $$ = p->max_numparam;
                        p->max_numparam = 0;
                    }
                ;

numparam	:   {
                        $$ = numparam_push(p);
                    }
                ;

it_id		:   {
                        $$ = p->it_id;
                        p->it_id = 0;
                    }
                ;

lambda		: tLAMBDA[lpar]
                    {
                        token_info_push(p, "->", &@lpar);
                        $$ = dyna_push(p);
                    }[dyna]<vars>
                  max_numparam numparam it_id allow_exits
                  f_larglist[args]
                    {
                        CMDARG_PUSH(0);
                    }
                  lambda_body[body]
                    {
                        int max_numparam = p->max_numparam;
                        ID it_id = p->it_id;
                        p->lex.lpar_beg = $lpar;
                        p->max_numparam = $max_numparam;
                        p->it_id = $it_id;
                        restore_block_exit(p, $allow_exits);
                        CMDARG_POP();
                        $args = args_with_numbered(p, $args, max_numparam, it_id, &@$);
                        $$ = new_lambda(p, $args, $body, &@$, &@lpar);
                    /*% ripper: lambda!($:args, $:body) %*/
                        numparam_pop(p, &$numparam);
                        dyna_pop(p, $dyna);
                    }
                ;

f_larglist	: '(' f_largs[args] opt_bv_decl ')'
                    {
                        p->ctxt.in_argdef = 0;
                        p->max_numparam = ORDINAL_PARAM;
                        $$ = new_block_parameters(p, $args, $opt_bv_decl, &@$, &@1, &@4);
                    /*% ripper: paren!($:args) %*/
                    }
                | f_largs[args]
                    {
                        p->ctxt.in_argdef = 0;
                        if (!p3_empty_parameters($args))
                            p->max_numparam = ORDINAL_PARAM;
                        $$ = new_block_parameters(p, $args, NULL, &@$, NULL, NULL);
                    }
                ;

lambda_body	: tLAMBEG compstmt(stmts) '}'
                    {
                        token_info_pop(p, "}", &@3);
                        $$ = new_lambda_body(p, $2, &@1, &@3);
                    /*% ripper: $:2 %*/
                    }
                | keyword_do_LAMBDA
                    {
                        COND_PUSH(0);
                        push_end_expect_token_locations(p, @1.start);
                    }
                  bodystmt k_end
                    {
                        COND_POP();
                        $$ = new_lambda_body(p, $3, &@1, &@4);
                    /*% ripper: $:3 %*/
                    }
                ;

do_block	: k_do_block do_body k_end
                    {
                        $$ = $2;
                        set_embraced_location(p, $$, &@1, &@3);
                    /*% ripper: $:2 %*/
                    }
                ;

block_call	: command do_block
                    {
                        $$ = command_add_block(p, $1, $2, &@$);
                    /*% ripper: method_add_block!($:1, $:2) %*/
                    }
                | block_call call_op2 operation2 opt_paren_args
                    {
                        $$ = method_add_arg(p, new_call(p, $1, $2, $3, NULL, &@$, &@2, &@3), $4, &@$);
                    /*% ripper: call!($:1, $:2, $:3) %*/
                        if ($4) {
                        /*% ripper: method_add_arg!($:$, $:4) %*/
                        }
                    }
                | block_call call_op2 operation2 opt_paren_args brace_block
                    {
                        $$ = new_command_qcall(p, $2, $1, $3, $4, $5, &@3, &@$, &@2);
                    /*% ripper: method_add_block!(command_call!($:1, $:2, $:3, $:4), $:5) %*/
                    }
                | block_call call_op2 operation2 command_args do_block
                    {
                        $$ = new_command_qcall(p, $2, $1, $3, $4, $5, &@3, &@$, &@2);
                    /*% ripper: method_add_block!(command_call!($:1, $:2, $:3, $:4), $:5) %*/
                    }
                | block_call call_op2 operation2 command_args cmd_brace_block
                    {
                        $$ = new_command_qcall(p, $2, $1, $3, $4, $5, &@3, &@$, &@2);
                    /*% ripper: method_add_block!(command_call!($:1, $:2, $:3, $:4), $:5) %*/
                    }
                | block_call call_op2 paren_args
                    {
                        $$ = method_add_arg(p, new_call(p, $1, $2, 0, NULL, &@$, &@2, NULL), $3, &@$);
                    /*% ripper: method_add_arg!(call!($:1, $:2, ID2VAL(idCall)), $:3) %*/
                    }
                ;

method_call	: fcall paren_args
                    {
                        $$ = method_add_arg(p, &$1->base, $2, &@$);
                    /*% ripper: method_add_arg!(fcall!($:1), $:2) %*/
                    }
                | primary_value call_op operation2 opt_paren_args
                    {
                        $$ = method_add_arg(p, new_call(p, $1, $2, $3, NULL, &@$, &@2, &@3), $4, &@$);
                    /*% ripper: call!($:1, $:2, $:3) %*/
                        if ($4) {
                        /*% ripper: method_add_arg!($:$, $:4) %*/
                        }
                    }
                | primary_value tCOLON2 operation2 paren_args
                    {
                        $$ = method_add_arg(p, new_call(p, $1, $2, $3, NULL, &@$, &@2, &@3), $4, &@$);
                    /*% ripper: method_add_arg!(call!($:1, $:2, $:3), $:4) %*/
                    }
                | primary_value tCOLON2 operation3
                    {
                        $$ = new_call(p, $1, $2, $3, NULL, &@$, &@2, &@3);
                    /*% ripper: call!($:1, $:2, $:3) %*/
                    }
                | primary_value call_op2 paren_args
                    {
                        $$ = method_add_arg(p, new_call(p, $1, $2, 0, NULL, &@$, &@2, NULL), $3, &@$);
                    /*% ripper: method_add_arg!(call!($:1, $:2, ID2VAL(idCall)), $:3) %*/
                    }
                | keyword_super paren_args
                    {
                        $$ = NEW_SUPER($2, &@$, &@1);
                    /*% ripper: super!($:2) %*/
                    }
                | keyword_super
                    {
                        $$ = NEW_ZSUPER(&@$);
                    /*% ripper: zsuper! %*/
                    }
                | primary_value '[' opt_call_args rbracket
                    {
                        $$ = new_aref(p, P3_AREF, $1, $3, &@$, &@2, &@4);
                    /*% ripper: aref!($:1, $:3) %*/
                    }
                ;

brace_block	: '{' brace_body '}'
                    {
                        $$ = $2;
                        set_embraced_location(p, $$, &@1, &@3);
                    /*% ripper: $:2 %*/
                    }
                | k_do do_body k_end
                    {
                        $$ = $2;
                        set_embraced_location(p, $$, &@1, &@3);
                    /*% ripper: $:2 %*/
                    }
                ;

brace_body	: {$$ = dyna_push(p);}[dyna]<vars>
                  max_numparam numparam it_id allow_exits
                  opt_block_param_def[args] compstmt(stmts)
                    {
                        int max_numparam = p->max_numparam;
                        ID it_id = p->it_id;
                        p->max_numparam = $max_numparam;
                        p->it_id = $it_id;
                        $args = args_with_numbered(p, $args, max_numparam, it_id, &@$);
                        $$ = NEW_ITER(P3_BRACE_BLOCK, $args, $compstmt, &@$);
                    /*% ripper: brace_block!($:args, $:compstmt) %*/
                        restore_block_exit(p, $allow_exits);
                        numparam_pop(p, &$numparam);
                        dyna_pop(p, $dyna);
                    }
                ;

do_body 	:   {
                        $$ = dyna_push(p);
                        CMDARG_PUSH(0);
                    }[dyna]<vars>
                  max_numparam numparam it_id allow_exits
                  opt_block_param_def[args] bodystmt
                    {
                        int max_numparam = p->max_numparam;
                        ID it_id = p->it_id;
                        p->max_numparam = $max_numparam;
                        p->it_id = $it_id;
                        $args = args_with_numbered(p, $args, max_numparam, it_id, &@$);
                        $$ = NEW_ITER(P3_DO_BLOCK, $args, $bodystmt, &@$);
                    /*% ripper: do_block!($:args, $:bodystmt) %*/
                        CMDARG_POP();
                        restore_block_exit(p, $allow_exits);
                        numparam_pop(p, &$numparam);
                        dyna_pop(p, $dyna);
                    }
                ;

case_args	: arg_value
                    {
                        check_literal_when(p, $arg_value, &@arg_value);
                        $$ = list_append(p, new_list(p, &@$), p3_from_node($arg_value), &@$);
                    /*% ripper: args_add!(args_new!, $:arg_value) %*/
                    }
                | tSTAR arg_value
                    {
                        $$ = args_add_star(p, p3_from_sequence(new_list(p, &@$)), $arg_value, &@$, &@tSTAR);
                    /*% ripper: args_add_star!(args_new!, $:arg_value) %*/
                    }
                | case_args[non_last_args] ',' arg_value
                    {
                        check_literal_when(p, $arg_value, &@arg_value);
                        $$ = list_append(p, $non_last_args, p3_from_node($arg_value), &@$);
                    /*% ripper: args_add!($:non_last_args, $:arg_value) %*/
                    }
                | case_args[non_last_args] ',' tSTAR arg_value
                    {
                        $$ = args_add_star(p, p3_from_sequence($non_last_args), $arg_value, &@$, &@tSTAR);
                    /*% ripper: args_add_star!($:non_last_args, $:arg_value) %*/
                    }
                ;

case_body	: k_when case_args then
                  compstmt(stmts)
                  cases
                    {
                        $$ = new_case_branch(p, P3_WHEN, p3_from_sequence($2), $4, $5, &@$, &@1, THEN_LOC($3, &@3));
                    /*% ripper: when!($:2, $:4, $:5) %*/
                    }
                ;

cases		: opt_else
                    {
                        $$ = p3_from_node($1);

                    }
                | case_body
                    {
                        $$ = p3_from_sequence($1);

                    }
                ;

p_pvtbl 	: {$$ = push_pvtbl(p);};
p_pktbl 	: {$$ = p->pktbl; p->pktbl = 0;};

p_in_kwarg	:   {
                        $$ = p->ctxt;
                        SET_LEX_STATE(EXPR_BEG|EXPR_LABEL);
                        p->command_start = FALSE;
                        p->ctxt.in_kwarg = 1;
                        p->ctxt.in_alt_pattern = 0;
                        p->ctxt.capture_in_pattern = 0;
                    }
                ;

p_case_body	: keyword_in
                  p_in_kwarg[ctxt] p_pvtbl p_pktbl
                  p_top_expr[expr] then
                    {
                        pop_pktbl(p, $p_pktbl);
                        pop_pvtbl(p, $p_pvtbl);
                        p->ctxt.in_kwarg = $ctxt.in_kwarg;
                        p->ctxt.in_alt_pattern = $ctxt.in_alt_pattern;
                        p->ctxt.capture_in_pattern = $ctxt.capture_in_pattern;
                    }
                  compstmt(stmts)
                  p_cases[cases]
                    {
                        $$ = new_case_branch(p, P3_IN, p3_from_node($expr), $compstmt, $cases, &@$, &@keyword_in, THEN_LOC($then, &@then));
                    /*% ripper: in!($:expr, $:compstmt, $:cases) %*/
                    }
                ;

p_cases 	: opt_else
                    {
                        $$ = p3_from_node($1);

                    }
                | p_case_body
                    {
                        $$ = p3_from_sequence($1);

                    }
                ;

p_top_expr	: p_top_expr_body
                | p_top_expr_body modifier_if expr_value
                    {
                        $$ = new_if(p, P3_IF_MOD, $3, $1, NULL, &@$, &@2, NULL, NULL);
                    /*% ripper: if_mod!($:3, $:1) %*/
                    }
                | p_top_expr_body modifier_unless expr_value
                    {
                        $$ = new_unless(p, P3_UNLESS_MOD, $3, $1, NULL, &@$, &@2, NULL, NULL);
                    /*% ripper: unless_mod!($:3, $:1) %*/
                    }
                ;

p_top_expr_body : p_expr
                | p_expr ','
                    {
                        struct p3_sequence *pre_args = new_list_with_item(p, $1);
                        $$ = NEW_ARYPTN(NULL, pre_args, new_implicit_rest(p, &@2), NULL, &@$, NULL, NULL);
                    /*% ripper: aryptn!(Qnil, [$:1], Qnil, Qnil) %*/
                    }
                | p_expr ',' p_args
                    {
                        $$ = NEW_ARYPTN(NULL, p3_to_sequence(p3_pattern_prepend(p, p3_from_node($1), p3_sequence_at(p3_from_sequence($3), 0))), p3_to_node(p3_sequence_at(p3_from_sequence($3), 1)), p3_to_sequence(p3_sequence_at(p3_from_sequence($3), 2)), &@$, NULL, NULL);
                    /*% ripper: aryptn!(Qnil, aryptn_pre_args(p, $:1, $:3[0]), *$:3[1..2]) %*/
                    }
                | p_find
                    {
                        $$ = NEW_FNDPTN(NULL, p3_to_node(p3_sequence_at(p3_from_sequence($1), 0)), p3_to_sequence(p3_sequence_at(p3_from_sequence($1), 1)), p3_to_node(p3_sequence_at(p3_from_sequence($1), 2)), &@$, NULL, NULL);
                    /*% ripper: fndptn!(Qnil, *$:1[0..2]) %*/
                    }
                | p_args_tail
                    {
                        $$ = NEW_ARYPTN(NULL, p3_to_sequence(p3_sequence_at(p3_from_sequence($1), 0)), p3_to_node(p3_sequence_at(p3_from_sequence($1), 1)), p3_to_sequence(p3_sequence_at(p3_from_sequence($1), 2)), &@$, NULL, NULL);
                    /*% ripper: aryptn!(Qnil, *$:1[0..2]) %*/
                    }
                | p_kwargs
                    {
                        $$ = NEW_HSHPTN(NULL, p3_to_sequence(p3_sequence_at(p3_from_sequence($1), 0)), p3_to_node(p3_sequence_at(p3_from_sequence($1), 1)), &@$, NULL, NULL);
                    /*% ripper: hshptn!(Qnil, *$:1[0..1]) %*/
                    }
                ;

p_expr		: p_as
                ;

p_as		: p_expr tASSOC p_variable
                    {
                        $$ = new_capture_pattern(p, $1, $3, &@2, &@$);
                    /*% ripper: binary!($:1, ID2VAL((id_assoc)), $:3) %*/
                    }
                | p_alt
                ;

p_alt		: p_alt[left] '|'[alt] p_alt_begin[ctxt] p_expr_basic[right]
                    {
                        if (pattern_has_capture(p, $left)) yyerror1(&@alt, "alternative pattern after variable capture");
                        p->ctxt.in_alt_pattern = $ctxt.in_alt_pattern;
                        $$ = new_alt_pattern(p, $left, $right, &@2, &@$);
                    /*% ripper: binary!($:left, ID2VAL(idOr), $:right) %*/
                    }
                | p_expr_basic
                ;

p_alt_begin	:   {
                        $$ = p->ctxt;
                        p->ctxt.in_alt_pattern = 1;
                    }
                ;

p_lparen	: '(' p_pktbl
                    {
                        $$ = $2;
                        @$ = @1;
                    /*% ripper: $:2 %*/
                    }
                ;

p_lbracket	: '[' p_pktbl
                    {
                        $$ = $2;
                        @$ = @1;
                    /*% ripper: $:2 %*/
                    }
                ;

p_expr_basic	: p_value
                | p_variable
                | p_const p_lparen[p_pktbl] p_args rparen
                    {
                        pop_pktbl(p, $p_pktbl);
                        $$ = NEW_ARYPTN($p_const, p3_to_sequence(p3_sequence_at(p3_from_sequence($p_args), 0)), p3_to_node(p3_sequence_at(p3_from_sequence($p_args), 1)), p3_to_sequence(p3_sequence_at(p3_from_sequence($p_args), 2)), &@$, &@p_pktbl, &@rparen);
                    /*% ripper: aryptn!($:p_const, *$:p_args[0..2]) %*/
                    }
                | p_const p_lparen[p_pktbl] p_find rparen
                    {
                        pop_pktbl(p, $p_pktbl);
                        $$ = NEW_FNDPTN($p_const, p3_to_node(p3_sequence_at(p3_from_sequence($p_find), 0)), p3_to_sequence(p3_sequence_at(p3_from_sequence($p_find), 1)), p3_to_node(p3_sequence_at(p3_from_sequence($p_find), 2)), &@$, &@p_pktbl, &@rparen);
                    /*% ripper: fndptn!($:p_const, *$:p_find[0..2]) %*/
                    }
                | p_const p_lparen[p_pktbl] p_kwargs rparen
                    {
                        pop_pktbl(p, $p_pktbl);
                        $$ = NEW_HSHPTN($p_const, p3_to_sequence(p3_sequence_at(p3_from_sequence($p_kwargs), 0)), p3_to_node(p3_sequence_at(p3_from_sequence($p_kwargs), 1)), &@$, &@p_pktbl, &@rparen);
                    /*% ripper: hshptn!($:p_const, *$:p_kwargs[0..1]) %*/
                    }
                | p_const '(' rparen
                    {
                        $$ = NEW_ARYPTN($p_const, NULL, NULL, NULL, &@$, &@2, &@rparen);
                        /*% ripper: aryptn!($:p_const, Qnil, Qnil, Qnil) %*/
                    }
                | p_const p_lbracket[p_pktbl] p_args rbracket
                    {
                        pop_pktbl(p, $p_pktbl);
                        $$ = NEW_ARYPTN($p_const, p3_to_sequence(p3_sequence_at(p3_from_sequence($p_args), 0)), p3_to_node(p3_sequence_at(p3_from_sequence($p_args), 1)), p3_to_sequence(p3_sequence_at(p3_from_sequence($p_args), 2)), &@$, &@p_pktbl, &@rbracket);
                    /*% ripper: aryptn!($:p_const, *$:p_args[0..2]) %*/
                    }
                | p_const p_lbracket[p_pktbl] p_find rbracket
                    {
                        pop_pktbl(p, $p_pktbl);
                        $$ = NEW_FNDPTN($p_const, p3_to_node(p3_sequence_at(p3_from_sequence($p_find), 0)), p3_to_sequence(p3_sequence_at(p3_from_sequence($p_find), 1)), p3_to_node(p3_sequence_at(p3_from_sequence($p_find), 2)), &@$, &@p_pktbl, &@rbracket);
                    /*% ripper: fndptn!($:p_const, *$:p_find[0..2]) %*/
                    }
                | p_const p_lbracket[p_pktbl] p_kwargs rbracket
                    {
                        pop_pktbl(p, $p_pktbl);
                        $$ = NEW_HSHPTN($p_const, p3_to_sequence(p3_sequence_at(p3_from_sequence($p_kwargs), 0)), p3_to_node(p3_sequence_at(p3_from_sequence($p_kwargs), 1)), &@$, &@p_pktbl, &@rbracket);
                    /*% ripper: hshptn!($:p_const, *$:p_kwargs[0..1]) %*/
                    }
                | p_const '[' rbracket
                    {
                        $$ = NEW_ARYPTN($p_const, NULL, NULL, NULL, &@$, &@2, &@rbracket);
                    /*% ripper: aryptn!($:p_const, Qnil, Qnil, Qnil) %*/
                    }
                | tLBRACK p_args rbracket
                    {
                        $$ = NEW_ARYPTN(NULL, p3_to_sequence(p3_sequence_at(p3_from_sequence($p_args), 0)), p3_to_node(p3_sequence_at(p3_from_sequence($p_args), 1)), p3_to_sequence(p3_sequence_at(p3_from_sequence($p_args), 2)), &@$, &@tLBRACK, &@rbracket);
                    /*% ripper: aryptn!(Qnil, *$:p_args[0..2]) %*/
                    }
                | tLBRACK p_find rbracket
                    {
                        $$ = NEW_FNDPTN(NULL, p3_to_node(p3_sequence_at(p3_from_sequence($p_find), 0)), p3_to_sequence(p3_sequence_at(p3_from_sequence($p_find), 1)), p3_to_node(p3_sequence_at(p3_from_sequence($p_find), 2)), &@$, &@tLBRACK, &@rbracket);
                    /*% ripper: fndptn!(Qnil, *$:p_find[0..2]) %*/
                    }
                | tLBRACK rbracket
                    {
                        $$ = NEW_ARYPTN(NULL, NULL, NULL, NULL, &@$, &@tLBRACK, &@rbracket);
                    /*% ripper: aryptn!(Qnil, Qnil, Qnil, Qnil) %*/
                    }
                | tLBRACE p_pktbl lex_ctxt[ctxt]
                    {
                        p->ctxt.in_kwarg = 0;
                    }
                  p_kwargs rbrace
                    {
                        pop_pktbl(p, $p_pktbl);
                        p->ctxt.in_kwarg = $ctxt.in_kwarg;
                        $$ = NEW_HSHPTN(NULL, p3_to_sequence(p3_sequence_at(p3_from_sequence($p_kwargs), 0)), p3_to_node(p3_sequence_at(p3_from_sequence($p_kwargs), 1)), &@$, &@tLBRACE, &@rbrace);
                    /*% ripper: hshptn!(Qnil, *$:p_kwargs[0..1]) %*/
                    }
                | tLBRACE rbrace
                    {
                        $$ = NEW_HSHPTN(NULL, NULL, NULL, &@$, &@tLBRACE, &@rbrace);
                    /*% ripper: hshptn!(Qnil, Qnil, Qnil) %*/
                    }
                | tLPAREN p_pktbl p_expr rparen
                    {
                        pop_pktbl(p, $p_pktbl);
                        $$ = new_paren(p, $p_expr, &@$, &@1, &@4, false);
                    /*% ripper: $:p_expr %*/
                    }
                ;

p_args		: p_expr
                    {
                        $$ = p3_to_sequence(p3_values(p, 3, p3_values(p, 1, p3_from_node($1)), P3_NONE, P3_NONE));
                    /*% ripper: [[$:1], Qnil, Qnil] %*/
                    }
                | p_args_head
                    {
                        $$ = p3_to_sequence(p3_values(p, 3, p3_from_sequence($1), P3_NONE, P3_NONE));
                    /*% ripper: [$:1, Qnil, Qnil] %*/
                    }
                | p_args_head p_arg
                    {
                        $$ = p3_to_sequence(p3_values(p, 3, p3_sequence_concat(p, p3_from_sequence($1), p3_from_sequence($2)), P3_NONE, P3_NONE));
                    /*% ripper: [rb_ary_concat($:1, $:2), Qnil, Qnil] %*/
                    }
                | p_args_head p_rest
                    {
                        $$ = p3_to_sequence(p3_values(p, 3, p3_from_sequence($1), p3_from_node($2), P3_NONE));
                    /*% ripper: [$:1, $:2, Qnil] %*/
                    }
                | p_args_head p_rest ',' p_args_post
                    {
                        $$ = p3_to_sequence(p3_values(p, 3, p3_from_sequence($1), p3_from_node($2), p3_from_sequence($4)));
                    /*% ripper: [$:1, $:2, $:4] %*/
                    }
                | p_args_tail
                ;

p_args_head	: p_arg ','
                    {
                        $$ = $1;
                        $$->trailing_comma = @2;
                    }
                | p_args_head p_arg ','
                    {
                        $$ = p3_to_sequence(p3_sequence_concat(p, p3_from_sequence($1), p3_from_sequence($2)));
                        $$->trailing_comma = @3;
                    /*% ripper: rb_ary_concat($:1, $:2) %*/
                    }
                ;

p_args_tail	: p_rest
                    {
                        $$ = p3_to_sequence(p3_values(p, 3, P3_NONE, p3_from_node($1), P3_NONE));
                    /*% ripper: [Qnil, $:1, Qnil] %*/
                    }
                | p_rest ',' p_args_post
                    {
                        $$ = p3_to_sequence(p3_values(p, 3, P3_NONE, p3_from_node($1), p3_from_sequence($3)));
                    /*% ripper: [Qnil, $:1, $:3] %*/
                    }
                ;

p_find		: p_rest ',' p_args_post ',' p_rest
                    {
                        $$ = p3_to_sequence(p3_values(p, 3, p3_from_node($1), p3_from_sequence($3), p3_from_node($5)));
                    /*% ripper: [$:1, $:3, $:5] %*/
                    }
                ;


p_rest		: tSTAR tIDENTIFIER
                    {
                        error_duplicate_pattern_variable(p, $2, &@2);
                    /*% ripper: var_field!($:2) %*/
                        $$ = NEW_SPLAT(assignable(p, $2, &@2), &@$, &@1);
                    }
                | tSTAR
                    {
                        $$ = NEW_SPLAT(NULL, &@$, &@1);
                    /*% ripper: var_field!(Qnil) %*/
                    }
                ;

p_args_post	: p_arg
                | p_args_post ',' p_arg
                    {
                        $$ = p3_to_sequence(p3_sequence_concat(p, p3_from_sequence($1), p3_from_sequence($3)));
                    /*% ripper: rb_ary_concat($:1, $:3) %*/
                    }
                ;

p_arg		: p_expr
                    {
                        $$ = p3_to_sequence(p3_values(p, 1, (p3_from_node($1))));
                    /*% ripper: [$:1] %*/
                    }
                ;

p_kwargs	: p_kwarg ',' p_any_kwrest
                    {
                        $$ = p3_to_sequence(p3_values(p, 2, (p3_from_sequence($1)), (p3_from_node($3))));
                    /*% ripper: [$:1, $:3] %*/
                    }
                | p_kwarg
                    {
                        $$ = p3_to_sequence(p3_values(p, 2, (p3_from_sequence($1)), (P3_NONE)));
                    /*% ripper: [$:1, Qnil] %*/
                    }
                | p_kwarg ','
                    {
                        $$ = p3_to_sequence(p3_values(p, 2, (p3_from_sequence($1)), (P3_NONE)));
                    /*% ripper: [$:1, Qnil] %*/
                    }
                | p_any_kwrest
                    {
                        $$ = p3_to_sequence(p3_values(p, 2, (p3_values(p, 0)), (p3_from_node($1))));
                    /*% ripper: [[], $:1] %*/
                    }
                ;

p_kwarg 	: p_kw
                    {
                        $$ = p3_to_sequence(p3_values(p, 1, (p3_from_sequence($1))));
                    /*% ripper[brace]: [$:1] %*/
                    }
                | p_kwarg ',' p_kw
                    {
                        $$ = p3_to_sequence(p3_sequence_push(p, p3_from_sequence($1), p3_from_sequence($3)));
                    /*% ripper: rb_ary_push($:1, $:3) %*/
                    }
                ;

p_kw		: p_kw_label p_expr
                    {
                        error_duplicate_pattern_key(p, rb_intern_str(pattern_key_string(p, $1)), &@1);
                        $$ = p3_to_sequence(p3_values(p, 2, (p3_from_node($1)), (p3_from_node($2))));
                    /*% ripper: [$:1, $:2] %*/
                    }
                | p_kw_label
                    {
                        ID id = rb_intern_str(pattern_key_string(p, $1));
                        error_duplicate_pattern_key(p, id, &@1);
                        if (id && !is_local_id(id)) {
                            yyerror1(&@1, "key must be valid as local variables");
                        }
                        error_duplicate_pattern_variable(p, id, &@1);
                        pm_node_t *target = new_implicit_pattern_target(p, id, (pm_symbol_node_t *)$1);
                        $$ = p3_to_sequence(p3_values(p, 2, p3_from_node($1), p3_from_node(target)));
                    /*% ripper: [$:1, Qnil] %*/
                    }
                ;

p_kw_label	: tLABEL
                    {
                        $$ = new_label(p, $1, &@1);

                    }
                | tSTRING_BEG string_contents tLABEL_END
                    {
                        YYLTYPE loc = location_span(@1.start, PM_LOCATION_END(&@3));
                        $$ = new_string_literal(p, P3_DYNA_SYMBOL, $2, 0, &loc);
                        if ($$->type != PM_SYMBOL_NODE) {
                            yyerror1(&loc, "symbol literal with interpolation is not allowed");
                            $$ = new_label(p, rb_intern_str(STR_NEW0()), &loc);
                        }
                        else if (rb_enc_str_coderange(pattern_key_string(p, $$)) == ENC_CODERANGE_BROKEN) {
                            yyerror1(&loc, "invalid symbol");
                            $$ = new_label(p, rb_intern_str(STR_NEW0()), &loc);
                        }
                    /*% ripper: $:2 %*/
                    }
                ;

p_kwrest	: kwrest_mark tIDENTIFIER
                    {
                        error_duplicate_pattern_variable(p, $2, &@2);
                        $$ = new_assoc_splat(p, assignable(p, $2, &@2), &@$, &@1);
                    /*% ripper: var_field!($:2) %*/
                    }
                | kwrest_mark
                    {
                        $$ = new_assoc_splat(p, NULL, &@$, &@1);
                    /*% ripper: Qnil %*/
                    }
                ;

p_kwnorest	: kwrest_mark keyword_nil
                    {
                        $$ = new_no_keywords(p, &@$, &@1, &@2);
                    }
                ;

p_any_kwrest	: p_kwrest
                | p_kwnorest
                    {
                        $$ = $1;
                    /*% ripper: var_field!(ID2VAL(idNil)) %*/
                    }
                ;

p_value 	: p_primitive
                | range_expr(p_primitive)
                | p_var_ref
                | p_expr_ref
                | p_const
                ;

p_primitive	: inline_primary
                | keyword_variable
                    {
                        $$ = gettable(p, $1, &@$);
                    /*% ripper: var_ref!($:1) %*/
                    }
                | lambda
                ;

p_variable	: tIDENTIFIER
                    {
                        error_duplicate_pattern_variable(p, $1, &@1);
                    /*% ripper: var_field!($:1) %*/
                        $$ = assignable(p, $1, &@$);
                    }
                ;

p_var_ref	: '^' tIDENTIFIER
                    {
                        if (!lvar_defined(p, $2) &&
                            !(dyna_in_block(p) && (NUMPARAM_ID_P($2) || $2 == idIt)))
                            yyerror1(&@2, "no such local variable");
                        $$ = new_pinned_variable(p, $2, &@$, &@1, &@2);
                    /*% ripper: var_ref!($:2) %*/
                    }
                | '^' nonlocal_var
                    {
                        $$ = new_pinned_variable(p, $2, &@$, &@1, &@2);
                    /*% ripper: var_ref!($:2) %*/
                    }
                ;

p_expr_ref	: '^' tLPAREN expr_value rparen
                    {
                        $$ = new_begin(p, $3, &@$, &@1, &@2, &@4);
                    /*% ripper: begin!($:3) %*/
                    }
                ;

p_const 	: tCOLON3 cname
                    {
                        $$ = NEW_COLON3(P3_TOP_CONST_REF, $2, &@$, &@1, &@2);
                    /*% ripper: top_const_ref!($:2) %*/
                    }
                | p_const tCOLON2 cname
                    {
                        $$ = NEW_COLON2(P3_CONST_PATH_REF, $1, $3, &@$, &@2, &@3);
                    /*% ripper: const_path_ref!($:1, $:3) %*/
                    }
                | tCONSTANT
                   {
                        $$ = gettable(p, $1, &@$);
                    /*% ripper: var_ref!($:1) %*/
                   }
                ;

opt_rescue	: k_rescue exc_list exc_var then
                  compstmt(stmts)
                  opt_rescue
                    {
                        YYLTYPE operator_loc = NULL_LOC;
                        if ($3) {
                            operator_loc = @3;
                            operator_loc.length = 2;
                        }
                        $$ = NEW_RESBODY($2, $3, $5, $6, &@$, &@1, &operator_loc, THEN_LOC($4, &@4));
                    /*% ripper: rescue!($:2, $:3, $:5, $:6) %*/
                    }
                | none
                ;

exc_list	: arg_value
                    {
                        $$ = p3_to_sequence(p3_values(p, 1, p3_from_node($1)));
                    /*% ripper: rb_ary_new3(1, $:1) %*/
                    }
                | mrhs
                    {

                    }
                | none
                ;

exc_var		: tASSOC lhs
                    {
                        $$ = $2;
                    /*% ripper: $:2 %*/
                    }
                | none
                ;

opt_ensure	: k_ensure stmts terms?
                    {
                        p->ctxt.in_rescue = $1.in_rescue;
                        uint32_t end = statement_end_offset(&@3, @3.length && $<num>3);
                        $$ = NEW_ENSURE($2, &@$, &@1, end);
                        void_expr(p, void_stmts(p, $2));
                    /*% ripper: ensure!($:2) %*/
                    }
                | none
                ;

literal		: numeric
                | symbol
                ;

strings		: string
                    {
                        $$ = $1;
                    /*% ripper: $:1 %*/
                    }
                ;

string		: tCHAR
                | string1
                | string string1
                    {
                        $$ = literal_concat(p, $1, $2, &@$);
                    /*% ripper: string_concat!($:1, $:2) %*/
                    }
                ;

string1		: tSTRING_BEG string_contents tSTRING_END
                    {
                        $$ = new_string_literal(p, P3_STRING_LITERAL, heredoc_dedent(p, $2, p->heredoc_indent, &@$), 0, &@$);
                    /*% ripper: $:2 %*/
                        if (p->heredoc_indent > 0) {
                        /*% ripper: heredoc_dedent!($:$, INT2NUM(%{p->heredoc_indent})) %*/
                            p->heredoc_indent = 0;
                        }
                    /*% ripper: string_literal!($:$) %*/
                    }
                ;

xstring		: tXSTRING_BEG xstring_contents tSTRING_END
                    {
                        $$ = new_string_literal(p, P3_XSTRING_LITERAL, heredoc_dedent(p, $2, p->heredoc_indent, &@$), 0, &@$);
                    /*% ripper: $:2 %*/
                        if (p->heredoc_indent > 0) {
                        /*% ripper: heredoc_dedent!($:$, INT2NUM(%{p->heredoc_indent})) %*/
                            p->heredoc_indent = 0;
                        }
                    /*% ripper: xstring_literal!($:$) %*/
                    }
                ;

regexp		: tREGEXP_BEG regexp_contents tREGEXP_END
                    {
                        $$ = new_string_literal(p, P3_REGEXP_LITERAL, $2, $3, &@$);
                    /*% ripper: regexp_literal!($:2, $:3) %*/
                    }
                ;

words		: words(tWORDS_BEG, word_list)
                ;

word_list	: /* none */
                    {
                        $$ = new_list(p, &@$);
                    /*% ripper: words_new! %*/
                    }
                | word_list word ' '+
                    {
                        $$ = p3_word_list_append(p, P3_WORDS_ADD, $1, $2, &@$);
                    /*% ripper: words_add!($:1, $:2) %*/
                    }
                ;

word		: string_content
                    {
                        $$ = string_append(p, new_string_content(p, &@$), $1, &@$);
                    /*% ripper[brace]: word_add!(word_new!, $:1) %*/
                    }
                | word string_content
                    {
                        $$ = string_append(p, $1, $2, &@$);
                    /*% ripper: word_add!($:1, $:2) %*/
                    }
                ;

symbols 	: words(tSYMBOLS_BEG, symbol_list)
                ;

symbol_list	: /* none */
                    {
                        $$ = new_list(p, &@$);
                    /*% ripper: symbols_new! %*/
                    }
                | symbol_list word ' '+
                    {
                        $$ = p3_word_list_append(p, P3_SYMBOLS_ADD, $1, $2, &@$);
                    /*% ripper: symbols_add!($:1, $:2) %*/
                    }
                ;

qwords		: words(tQWORDS_BEG, qword_list)
                ;

qsymbols	: words(tQSYMBOLS_BEG, qsym_list)
                ;

qword_list	: /* none */
                    {
                        $$ = new_list(p, &@$);
                    /*% ripper: qwords_new! %*/
                    }
                | qword_list tSTRING_CONTENT ' '+
                    {
                        $$ = p3_word_list_append(p, P3_QWORDS_ADD, $1, $2, &@$);
                    /*% ripper: qwords_add!($:1, $:2) %*/
                    }
                ;

qsym_list	: /* none */
                    {
                        $$ = new_list(p, &@$);
                    /*% ripper: qsymbols_new! %*/
                    }
                | qsym_list tSTRING_CONTENT ' '+
                    {
                        $$ = p3_word_list_append(p, P3_QSYMBOLS_ADD, $1, $2, &@$);
                    /*% ripper: qsymbols_add!($:1, $:2) %*/
                    }
                ;

string_contents	: /* none */
                    {
                        $$ = new_string_content(p, &@$);
                    /*% ripper: string_content! %*/
                    }
                | string_contents string_content
                    {
                        $$ = string_append(p, $1, $2, &@$);
                    /*% ripper: string_add!($:1, $:2) %*/
                    }
                ;

xstring_contents: /* none */
                    {
                        $$ = new_string_content(p, &@$);
                    /*% ripper: xstring_new! %*/
                    }
                | xstring_contents string_content
                    {
                        $$ = string_append(p, $1, $2, &@$);
                    /*% ripper: xstring_add!($:1, $:2) %*/
                    }
                ;

regexp_contents	: /* none */
                    {
                        $$ = new_string_content(p, &@$);
                    /*% ripper: regexp_new! %*/
                    }
                | regexp_contents string_content
                    {
                        $$ = string_append(p, $1, $2, &@$);
                    /*% ripper: regexp_add!($:1, $:2) %*/
                    }
                ;

string_content	: tSTRING_CONTENT[content]
                    {
                        $$ = $content;
                    /*% ripper[brace]: $:content %*/
                    }
                | tSTRING_DVAR[state]
                    {
                        $$ = p->lex.strterm;
                        p->lex.strterm = 0;
                        SET_LEX_STATE(EXPR_BEG);
                    }[strterm]<strterm>
                  string_dvar[dvar]
                    {
                        p->lex.strterm = $strterm;
                        $$ = new_dvar(p, $dvar, &@$, &@state);
                    /*% ripper: string_dvar!($:dvar) %*/
                    }
                | tSTRING_DBEG[state]
                    {
                        CMDARG_PUSH(0);
                        COND_PUSH(0);
                        $$ = p->lex.strterm;
                        p->lex.strterm = 0;
                        SET_LEX_STATE(EXPR_BEG);
                    }[term]<strterm>
                    {
                        $$ = p->lex.brace_nest;
                        p->lex.brace_nest = 0;
                    }[brace]<num>
                    {
                        $$ = p->lex.lpar_beg;
                        p->lex.lpar_beg = -1;
                    }[lpar]<num>
                    {
                        $$ = p->heredoc_indent;
                        p->heredoc_indent = 0;
                    }[indent]<num>
                  compstmt(stmts) string_dend
                    {
                        COND_POP();
                        CMDARG_POP();
                        p->lex.strterm = $term;
                        SET_LEX_STATE($state);
                        p->lex.brace_nest = $brace;
                        p->lex.lpar_beg = $lpar;
                        p->heredoc_indent = $indent;
                        p->heredoc_line_indent = -1;
                        $$ = new_embexpr(p, $compstmt, &@$, &@state, &@string_dend);
                    /*% ripper: string_embexpr!($:compstmt) %*/
                    }
                ;

string_dend	: tSTRING_DEND
                | END_OF_INPUT
                ;

string_dvar	: nonlocal_var
                    {
                        $$ = gettable(p, $1, &@$);
                    /*% ripper: var_ref!($:1) %*/
                    }
                | backref
                ;

symbol		: ssym
                | dsym
                ;

ssym		: tSYMBEG sym
                    {
                        SET_LEX_STATE(EXPR_END);
                        $$ = NEW_SYM($2, &@$, &@1, &@2);
                    /*% ripper: symbol_literal!(symbol!($:2)) %*/
                    }
                ;

sym		: fname
                | nonlocal_var
                ;

dsym		: tSYMBEG string_contents tSTRING_END
                    {
                        SET_LEX_STATE(EXPR_END);
                        $$ = new_string_literal(p, P3_DYNA_SYMBOL, $2, 0, &@$);
                    /*% ripper: dyna_symbol!($:2) %*/
                    }
                ;

numeric 	: simple_numeric
                | tUMINUS_NUM simple_numeric   %prec tLOWEST
                    {
                        $$ = $2;
                        negate_lit(p, $$, &@$);
                    /*% ripper: unary!(ID2VAL(idUMinus), $:2) %*/
                    }
                ;

simple_numeric	: tINTEGER
                | tFLOAT
                | tRATIONAL
                | tIMAGINARY
                ;

nonlocal_var	: tIVAR
                | tGVAR
                | tCVAR
                ;

user_variable	: ident_or_const
                | nonlocal_var
                ;

keyword_variable: keyword_nil {$$ = KWD2EID(nil, $1);}
                | keyword_self {$$ = KWD2EID(self, $1);}
                | keyword_true {$$ = KWD2EID(true, $1);}
                | keyword_false {$$ = KWD2EID(false, $1);}
                | keyword__FILE__ {$$ = KWD2EID(_FILE__, $1);}
                | keyword__LINE__ {$$ = KWD2EID(_LINE__, $1);}
                | keyword__ENCODING__ {$$ = KWD2EID(_ENCODING__, $1);}
                ;

var_ref		: user_variable
                    {
                        if (!($$ = gettable(p, $1, &@$))) $$ = NEW_ERROR(&@$);
                        if (ifdef_ripper(id_is_var(p, $1), false)) {
                        /*% ripper: var_ref!($:1) %*/
                        }
                        else {
                        /*% ripper: vcall!($:1) %*/
                        }
                    }
                | keyword_variable
                    {
                        $$ = gettable(p, $1, &@$);
                    /*% ripper: var_ref!($:1) %*/
                    }
                ;

var_lhs		: user_or_keyword_variable
                    {
                    /*% ripper: var_field!($:1) %*/
                        $$ = assignable(p, $1, &@$);
                    }
                ;

backref		: tNTH_REF
                | tBACK_REF
                ;

superclass	: '<'
                    {
                        SET_LEX_STATE(EXPR_BEG);
                        p->command_start = TRUE;
                    }
                  expr_value term
                    {
                        $$ = $3;
                    /*% ripper: $:3 %*/
                    }
                | none
                ;

f_opt_paren_args: f_paren_args
                | f_empty_arg
                    {
                        p->ctxt.in_argdef = 0;
                    }
                ;

f_empty_arg	: /* none */
                    {
                        $$ = new_args(p, NULL, NULL, NULL, NULL, NULL, &@$);
                    /*% ripper: params!(Qnil, Qnil, Qnil, Qnil, Qnil, Qnil, Qnil) %*/
                    }
                ;

f_paren_args	: '(' f_args rparen
                    {
                        $$ = $2;
                    /*% ripper: paren!($:2) %*/
                        SET_LEX_STATE(EXPR_BEG);
                        p->command_start = TRUE;
                        p->ctxt.in_argdef = 0;
                        set_args_parentheses(p, $$, &@1, &@3);
                    }
                ;

f_arglist	: f_paren_args
                |   {
                        $$ = p->ctxt;
                        p->ctxt.in_kwarg = 1;
                        p->ctxt.in_argdef = 1;
                        SET_LEX_STATE(p->lex.state|EXPR_LABEL);
                    }<ctxt>
                  f_args term
                    {
                        p->ctxt.in_kwarg = $1.in_kwarg;
                        p->ctxt.in_argdef = 0;
                        $$ = $2;
                        SET_LEX_STATE(EXPR_BEG);
                        p->command_start = TRUE;
                    /*% ripper: $:2 %*/
                    }
                ;

args_tail	: args_tail_basic(arg_value, opt_comma)
                | args_forward
                    {
                        add_forwarding_args(p);
                        $$ = new_args_tail(p, NULL, $args_forward, NULL, &@$);
                    /*% ripper: [Qnil, $:args_forward, Qnil] %*/
                    }
                ;

largs_tail	: args_tail_basic(arg_value, none)
                | args_forward
                    {
                        yyerror1(&@1, "unexpected ...");
                        add_forwarding_args(p);
                        $$ = new_args_tail(p, NULL, $args_forward, NULL, &@$);
                    /*% ripper: [Qnil, $:args_forward, Qnil] %*/
                    }
                ;

%rule args-list(value, tail) <node_args>
                : f_arg[pre] ',' f_opt_arg(value)[opt] ',' f_rest_arg[rest] tail
                    {
                        $$ = new_args(p, $pre, $opt, $rest, NULL, $tail, &@$);
                    /*% ripper: params!($:pre, $:opt, $:rest, Qnil, *$:tail[0..2]) %*/
                    }
                | f_arg[pre] ',' f_opt_arg(value)[opt] ',' f_rest_arg[rest] ',' f_arg[post] tail
                    {
                        $$ = new_args(p, $pre, $opt, $rest, $post, $tail, &@$);
                    /*% ripper: params!($:pre, $:opt, $:rest, $:post, *$:tail[0..2]) %*/
                    }
                | f_arg[pre] ',' f_opt_arg(value)[opt] tail
                    {
                        $$ = new_args(p, $pre, $opt, NULL, NULL, $tail, &@$);
                    /*% ripper: params!($:pre, $:opt, Qnil, Qnil, *$:tail[0..2]) %*/
                    }
                | f_arg[pre] ',' f_opt_arg(value)[opt] ',' f_arg[post] tail
                    {
                        $$ = new_args(p, $pre, $opt, NULL, $post, $tail, &@$);
                    /*% ripper: params!($:pre, $:opt, Qnil, $:post, *$:tail[0..2]) %*/
                    }
                | f_arg[pre] ',' f_rest_arg[rest] tail
                    {
                        $$ = new_args(p, $pre, NULL, $rest, NULL, $tail, &@$);
                    /*% ripper: params!($:pre, Qnil, $:rest, Qnil, *$:tail[0..2]) %*/
                    }
                | f_arg[pre] ',' f_rest_arg[rest] ',' f_arg[post] tail
                    {
                        $$ = new_args(p, $pre, NULL, $rest, $post, $tail, &@$);
                    /*% ripper: params!($:pre, Qnil, $:rest, $:post, *$:tail[0..2]) %*/
                    }
                | f_opt_arg(value)[opt] ',' f_rest_arg[rest] tail
                    {
                        $$ = new_args(p, NULL, $opt, $rest, NULL, $tail, &@$);
                    /*% ripper: params!(Qnil, $:opt, $:rest, Qnil, *$:tail[0..2]) %*/
                    }
                | f_opt_arg(value)[opt] ',' f_rest_arg[rest] ',' f_arg[post] tail
                    {
                        $$ = new_args(p, NULL, $opt, $rest, $post, $tail, &@$);
                    /*% ripper: params!(Qnil, $:opt, $:rest, $:post, *$:tail[0..2]) %*/
                    }
                | f_opt_arg(value)[opt] tail
                    {
                        $$ = new_args(p, NULL, $opt, NULL, NULL, $tail, &@$);
                    /*% ripper: params!(Qnil, $:opt, Qnil, Qnil, *$:tail[0..2]) %*/
                    }
                | f_opt_arg(value)[opt] ',' f_arg[post] tail
                    {
                        $$ = new_args(p, NULL, $opt, NULL, $post, $tail, &@$);
                    /*% ripper: params!(Qnil, $:opt, Qnil, $:post, *$:tail[0..2]) %*/
                    }
                | f_rest_arg[rest] tail
                    {
                        $$ = new_args(p, NULL, NULL, $rest, NULL, $tail, &@$);
                    /*% ripper: params!(Qnil, Qnil, $:rest, Qnil, *$:tail[0..2]) %*/
                    }
                | f_rest_arg[rest] ',' f_arg[post] tail
                    {
                        $$ = new_args(p, NULL, NULL, $rest, $post, $tail, &@$);
                    /*% ripper: params!(Qnil, Qnil, $:rest, $:post, *$:tail[0..2]) %*/
                    }
                ;

%rule tail-only-args(tail) <node_args>
                : tail
                    {
                        $$ = new_args(p, NULL, NULL, NULL, NULL, $tail, &@$);
                    /*% ripper: params!(Qnil, Qnil, Qnil, Qnil, *$:tail[0..2]) %*/
                    }
                ;

%rule f_args-list(tail, trailing) <node_args>
                : args-list(arg_value, opt_args_tail(tail, trailing))
                | f_arg[pre] opt_args_tail(tail, trailing)[tail]
                    {
                        $$ = new_args(p, $pre, NULL, NULL, NULL, $tail, &@$);
                    /*% ripper: params!($:pre, Qnil, Qnil, Qnil, *$:tail[0..2]) %*/
                    }
                | tail-only-args(tail)
                | f_empty_arg
                ;

f_args		: f_args-list(args_tail, opt_comma)
                ;

f_largs		: f_args-list(largs_tail, none)
                ;

args_forward	: tBDOT3
                    {
                        $$ = new_args_forward(p, &@$);
                    /*% ripper: args_forward! %*/
                    }
                ;

f_bad_arg	: tCONSTANT
                    {
                        static const char mesg[] = "formal argument cannot be a constant";
                    /*%%%*/
                        yyerror1(&@1, mesg);
                    /*% %*/
                        $$ = 0;
                    /*% ripper[error]: param_error!(ERR_MESG(), $:1) %*/
                    }
                | tIVAR
                    {
                        static const char mesg[] = "formal argument cannot be an instance variable";
                    /*%%%*/
                        yyerror1(&@1, mesg);
                    /*% %*/
                        $$ = 0;
                    /*% ripper[error]: param_error!(ERR_MESG(), $:1) %*/
                    }
                | tGVAR
                    {
                        static const char mesg[] = "formal argument cannot be a global variable";
                    /*%%%*/
                        yyerror1(&@1, mesg);
                    /*% %*/
                        $$ = 0;
                    /*% ripper[error]: param_error!(ERR_MESG(), $:1) %*/
                    }
                | tCVAR
                    {
                        static const char mesg[] = "formal argument cannot be a class variable";
                    /*%%%*/
                        yyerror1(&@1, mesg);
                    /*% %*/
                        $$ = 0;
                    /*% ripper[error]: param_error!(ERR_MESG(), $:1) %*/
                    }
                ;

f_norm_arg	: f_bad_arg
                | tIDENTIFIER
                    {
                        VALUE e = formal_argument_error(p, $$ = $1);
                        if (RTEST(e)) {
#ifndef RIPPER
                            yyerror1(&@$, StringValueCStr(e));
#endif
                            /*% ripper[error]: param_error!(?e, $:1) %*/
                        }
                        p->max_numparam = ORDINAL_PARAM;
                    }
                ;

f_arg_asgn	: f_norm_arg
                    {
                        arg_var(p, $1);
                        $$ = $1;
                    }
                ;

f_arg_item	: f_arg_asgn
                    {
                        $$ = new_required_arg(p, $1, &@1);
                    /*% ripper: $:1 %*/
                    }
                | tLPAREN f_margs rparen
                    {
                        $$ = new_mlhs_paren(p, p3_from_sequence($2), &@$, &@1, &@3);
                    /*% ripper: mlhs_paren!($:2) %*/
                    }
                ;

f_arg		: f_arg_item
                    {
                        $$ = p3_to_sequence(p3_values(p, 1, p3_from_node($1)));
                    /*% ripper[brace]: rb_ary_new3(1, $:1) %*/
                    }
                | f_arg ',' f_arg_item
                    {
                        $$ = p3_to_sequence(p3_sequence_push(p, p3_from_sequence($1), p3_from_node($3)));
                    /*% ripper: rb_ary_push($:1, $:3) %*/
                    }
                ;


f_label 	: tLABEL
                    {
                        VALUE e = formal_argument_error(p, $$ = $1);
                        if (RTEST(e)) {
#ifndef RIPPER
                            yyerror1(&@$, StringValueCStr(e));
#endif
                            /*% ripper[error]: param_error!(?e, $:1) %*/
                        }
                        arg_var(p, $1);
                        /*% ripper: $:1 %*/
                        p->max_numparam = ORDINAL_PARAM;
                        p->ctxt.in_argdef = 0;
                    }
                ;

kwrest_mark	: tPOW
                | tDSTAR
                ;

f_no_kwarg	: p_kwnorest
                    {
                        $$ = $1;
                    /*% ripper: nokw_param!(Qnil) %*/
                    }
                ;

f_kwrest	: kwrest_mark tIDENTIFIER
                    {
                        arg_var(p, shadowing_lvar(p, $2));
                        $$ = new_kwrest_arg(p, $2, &@$, &@1, &@2);
                    /*% ripper: kwrest_param!($:2) %*/
                    }
                | kwrest_mark
                    {
                        arg_var(p, idFWD_KWREST);
                        $$ = new_kwrest_arg(p, 0, &@$, &@1, NULL);
                    /*% ripper: kwrest_param!(Qnil) %*/
                    }
                ;

restarg_mark	: '*'
                | tSTAR
                ;

f_rest_arg	: restarg_mark tIDENTIFIER
                    {
                        arg_var(p, shadowing_lvar(p, $2));
                        $$ = new_rest_arg(p, $2, &@$, &@1, &@2);
                    /*% ripper: rest_param!($:2) %*/
                    }
                | restarg_mark
                    {
                        arg_var(p, idFWD_REST);
                        $$ = new_rest_arg(p, 0, &@$, &@1, NULL);
                    /*% ripper: rest_param!(Qnil) %*/
                    }
                ;

blkarg_mark	: '&'
                | tAMPER
                ;

f_block_arg	: blkarg_mark tIDENTIFIER
                    {
                        arg_var(p, shadowing_lvar(p, $2));
                        $$ = new_block_arg(p, $2, &@$, &@1, &@2);
                    /*% ripper: blockarg!($:2) %*/
                    }
                | blkarg_mark keyword_nil
                    {
                        $$ = new_block_arg(p, idNil, &@$, &@1, &@2);
                    /*% ripper: blockarg!(ID2VAL(idNil)) %*/
                    }
                | blkarg_mark
                    {
                        arg_var(p, idFWD_BLOCK);
                        $$ = new_block_arg(p, 0, &@$, &@1, NULL);
                    /*% ripper: blockarg!(Qnil) %*/
                    }
                ;

opt_comma	: ','?
                    {
                        $$ = NULL;
                    /*% ripper: Qnil %*/
                    }
                ;


singleton	: value_expr(singleton_expr)
                    {
                        pm_node_t *expr = last_expr_node($1);
                        switch (expr->type) {
                          case PM_ARRAY_NODE:
                            if (!literal_array_p((const pm_array_node_t *)expr)) break;
                            /* fall through */
                          case PM_STRING_NODE:
                          case PM_INTERPOLATED_STRING_NODE:
                          case PM_X_STRING_NODE:
                          case PM_INTERPOLATED_X_STRING_NODE:
                          case PM_REGULAR_EXPRESSION_NODE:
                          case PM_INTERPOLATED_REGULAR_EXPRESSION_NODE:
                          case PM_SYMBOL_NODE:
                          case PM_SOURCE_LINE_NODE:
                          case PM_SOURCE_FILE_NODE:
                          case PM_SOURCE_ENCODING_NODE:
                          case PM_INTEGER_NODE:
                          case PM_FLOAT_NODE:
                          case PM_RATIONAL_NODE:
                          case PM_IMAGINARY_NODE:
                          case PM_INTERPOLATED_SYMBOL_NODE: {
                            yyerror1(&expr->location, "can't define singleton method for literals");
                            break;
                          }
                          default:
                            break;
                        }
                        $$ = $1;
                    }
                ;

singleton_expr	: var_ref
                | '('
                    {
                        SET_LEX_STATE(EXPR_BEG);
                        p->ctxt.in_argdef = 0;
                    }
                  expr rparen
                    {
                        p->ctxt.in_argdef = 1;

                        $$ = new_paren(p, $3, &@$, &@1, &@rparen, false);
                    /*% ripper: paren!($:3) %*/
                    }
                ;

assoc_list	: none
                | assocs trailer
                    {
                        $$ = new_mrhs(p, $1, &@$);
                    /*% ripper: assoclist_from_args!($:1) %*/
                    }
                ;

assocs		: assoc
                    {
                        $$ = p3_to_sequence(p3_values(p, 1, p3_from_node($1)));
                    /*% ripper[brace]: rb_ary_new3(1, $:1) %*/
                    }
                | assocs ',' assoc
                    {
                        $$ = p3_to_sequence(p3_sequence_push(p, p3_from_sequence($1), p3_from_node($3)));
                    /*% ripper: rb_ary_push($:1, $:3) %*/
                    }
                ;

assoc		: arg_value tASSOC arg_value
                    {
                        $$ = new_assoc(p, $1, $3, &@2, &@$);
                    /*% ripper: assoc_new!($:1, $:3) %*/
                    }
                | tLABEL arg_value
                    {
                        $$ = new_assoc(p, new_label(p, $1, &@1), $2, NULL, &@$);
                    /*% ripper: assoc_new!($:1, $:2) %*/
                    }
                | tLABEL
                    {
                        $$ = new_assoc(p, new_label(p, $1, &@1), NULL, NULL, &@$);
                    /*% ripper: assoc_new!($:1, Qnil) %*/
                    }
                | tSTRING_BEG string_contents tLABEL_END arg_value
                    {
                        $$ = new_assoc(p, new_string_literal(p, P3_DYNA_SYMBOL, $2, 0, &@$), $4, NULL, &@$);
                    /*% ripper: assoc_new!(dyna_symbol!($:2), $:4) %*/
                    }
                | tDSTAR arg_value
                    {
                        $$ = new_assoc_splat(p, $2, &@$, &@1);
                    /*% ripper: assoc_splat!($:2) %*/
                    }
                | tDSTAR
                    {
                        forwarding_arg_check(p, idFWD_KWREST, idFWD_ALL, "keyword rest");
                        $$ = new_assoc_splat(p, NULL, &@$, &@1);
                    /*% ripper: assoc_splat!(Qnil) %*/
                    }
                ;

%rule %inline operation : ident_or_const
                        | tFID
                        ;

operation2	: operation
                | op
                ;

operation3	: tIDENTIFIER
                | tFID
                | op
                ;

dot_or_colon	: '.'
                | tCOLON2
                ;

call_op 	: '.'
                | tANDDOT
                ;

call_op2	: call_op
                | tCOLON2
                ;

rparen		: '\n'? ')' { @$ = @2; }
                ;

rbracket	: '\n'? ']' { @$ = @2; }
                ;

rbrace		: '\n'? '}' { @$ = @2; }
                ;

trailer		: '\n'?
                | ','
                ;

term		: ';'
                    {
                        token_flush(p);
                        if (p->ctxt.in_defined) {
                            p->ctxt.has_trailing_semicolon = 1;
                        }
                        $$ = 1;
                    }
                | '\n'
                    {
                        token_flush(p);
                        $$ = 0;
                    }
                ;

terms		: term
                | terms ';' {$$ = 1;}
                ;

none		: /* none */
                    {
                        $$ = 0;
                    /*% ripper: Qnil %*/
                    }
                ;
%%
# undef p
# undef yylex
# undef yylval
# define yylval  (*p->lval)

static int regx_options(struct parser_params *p);
static int tokadd_string(struct parser_params*,int,int,int,long*,rb_encoding**,rb_encoding**);
static void tokaddmbc(struct parser_params *p, int c, rb_encoding *enc);
static enum yytokentype parse_string(struct parser_params *p, rb_strterm_literal_t *quote);
static enum yytokentype here_document(struct parser_params *p, rb_strterm_heredoc_t *here);
static pm_node_t *new_number_literal(struct parser_params *p, enum yytokentype type, int base, int seen_point, enum rb_numeric_type numeric_type);

static void
parse3_set_literal(struct parser_params *p, p3_value_t value)
{
    p->prism->literal = value;
    if (value.kind == P3_NODE) p->lval->node = value.node;
    else p->lval->value = value;
}
#define set_parser_s_value(x) parse3_set_literal(p, (x))

# define parse3_string_payload(p,x) parse3_string(p,(x))
# define set_yylval_str(x) \
do { \
  rb_parser_string_t *string = (x); \
  string_buffer_append(p, string); \
  set_parser_s_value(parse3_string_payload(p, string)); \
} while(0)
# define set_yylval_num(x) { yylval.num = (x); p->prism->literal = p3_number(x); }
# define set_yylval_id(x) (yylval.id = (x))
# define set_yylval_name(x) set_yylval_id(x)
# define yylval_id() (yylval.id)

#define set_yylval_noname() set_yylval_id(keyword_nil)
#define has_delayed_token(p) (p->delayed.token != NULL)

#define literal_flush(p, ptr) ((void)(ptr))

static int
parse3_has_token(struct parser_params *p)
{
    if (p->lex.pcur < p->lex.ptok) rb_raise(rb_eRuntimeError, "lex.pcur < lex.ptok");
    return p->lex.pcur > p->lex.ptok;
}

static void
parse3_set_token(struct parser_params *p, int kind, p3_value_t value)
{
    switch (kind) {
      case tINTEGER: case tFLOAT: case tRATIONAL: case tIMAGINARY: case tCHAR: case tNTH_REF: case tBACK_REF: case tSTRING_CONTENT:
        p->lval->node = p3_to_node(value);
        break;
      default:
        break;
    }
}

static p3_value_t
parse3_token_value(struct parser_params *p, enum yytokentype t)
{
    p3_value_t str = p3_text_encoded(p->prism, p->lex.ptok, p->lex.pcur - p->lex.ptok, p->enc);
    RUBY_SET_YYLLOC(*p->yylloc);
    p3_value_t rval = parse3_scan(p, t, str);
    RUBY_SET_YYLLOC(*p->yylloc);
    token_flush(p);
    return rval;
}

static void
parse3_dispatch_token(struct parser_params *p, enum yytokentype t)
{
    if (!parse3_has_token(p)) return;

    parse3_set_token(p, t, parse3_token_value(p, t));
}
#define dispatch_scan_event(p, t) parse3_dispatch_token(p, t)

static void
parse3_dispatch_delayed_token(struct parser_params *p, enum yytokentype t)
{
    /* save and adjust the location to delayed token for callbacks */
    int saved_line = p->ruby_sourceline;
    YYLTYPE saved_location = *p->yylloc;
    const char *saved_tokp = p->lex.ptok;
    p3_value_t s_value;
    p3_value_t str;

    if (!has_delayed_token(p)) return;
    p->ruby_sourceline = p->delayed.beg_line;
    p->lex.ptok = p->lex.pbeg + p->delayed.beg_col;
    str = p3_text_encoded(p->prism, p->delayed.token->ptr, p->delayed.token->len, p->delayed.token->enc);
    rb_parser_string_free(p, p->delayed.token);
    p->delayed.token = NULL;
    RUBY_SET_YYLLOC_OF_DELAYED_TOKEN(*p->yylloc);
    s_value = parse3_scan(p, t, str);
    parse3_set_token(p, t, s_value);
#ifdef RIPPER
    *p->yylloc = saved_location;
#else
    (void)saved_location;
#endif
    p->delayed.token = NULL;
    p->ruby_sourceline = saved_line;
    p->lex.ptok = saved_tokp;
}
#define dispatch_delayed_token(p, t) parse3_dispatch_delayed_token(p, t)

static inline int
is_identchar(struct parser_params *p, const char *ptr, const char *MAYBE_UNUSED(ptr_end), rb_encoding *enc)
{
    return rb_enc_isalnum((unsigned char)*ptr, enc) || *ptr == '_' || !ISASCII(*ptr);
}

static inline bool
peek_word_at(struct parser_params *p, const char *str, size_t len, int at)
{
    const char *ptr = p->lex.pcur + at;
    if (lex_eol_ptr_n_p(p, ptr, len-1)) return false;
    if (memcmp(ptr, str, len)) return false;
    if (lex_eol_ptr_n_p(p, ptr, len)) return true;
    switch (ptr[len]) {
      case '!': case '?': return false;
    }
    return !is_identchar(p, ptr+len, p->lex.pend, p->enc);
}

static inline int
parser_is_identchar(struct parser_params *p)
{
    return !(p)->eofp && is_identchar(p, p->lex.pcur-1, p->lex.pend, p->enc);
}

static inline int
parser_isascii(struct parser_params *p)
{
    return ISASCII(*(p->lex.pcur-1));
}

static void
token_info_setup(struct parser_params *p, token_info *ptinfo, const char *ptr, const YYLTYPE *loc)
{
    int column = 1, nonspc = 0, i;
    ptinfo->beg = source_position(p, loc->start);
    for (i = 0; i < ptinfo->beg.column; i++, ptr++) {
        if (*ptr == '\t') {
            column = (((column - 1) / TAB_WIDTH) + 1) * TAB_WIDTH;
        }
        column++;
        if (*ptr != ' ' && *ptr != '\t') {
            nonspc = 1;
        }
    }

    ptinfo->indent = column;
    ptinfo->nonspc = nonspc;
}

static void
token_info_push(struct parser_params *p, const char *token, const YYLTYPE *loc)
{
    token_info *ptinfo;

    if (!p->token_info_enabled) return;
    ptinfo = ALLOC(token_info);
    ptinfo->token = token;
    ptinfo->next = p->token_info;
    token_info_setup(p, ptinfo, p->lex.pbeg, loc);

    p->token_info = ptinfo;
}

static void
token_info_pop(struct parser_params *p, const char *token, const YYLTYPE *loc)
{
    token_info *ptinfo_beg = p->token_info;

    if (!ptinfo_beg) return;

    /* indentation check of matched keywords (begin..end, if..end, etc.) */
    token_info_warn(p, token, ptinfo_beg, 1, loc);

    p->token_info = ptinfo_beg->next;
    ruby_xfree_sized(ptinfo_beg, sizeof(*ptinfo_beg));
}

static void
token_info_drop(struct parser_params *p, const char *token, uint32_t start)
{
    token_info *ptinfo_beg = p->token_info;

    if (!ptinfo_beg) return;
    p->token_info = ptinfo_beg->next;

    rb_code_position_t beg_pos = source_position(p, start);
    if (ptinfo_beg->beg.lineno != beg_pos.lineno ||
        ptinfo_beg->beg.column != beg_pos.column ||
        strcmp(ptinfo_beg->token, token)) {
        compile_error(p, "token position mismatch: %d:%d:%s expected but %d:%d:%s",
                      beg_pos.lineno, beg_pos.column, token,
                      ptinfo_beg->beg.lineno, ptinfo_beg->beg.column,
                      ptinfo_beg->token);
    }

    ruby_xfree_sized(ptinfo_beg, sizeof(*ptinfo_beg));
}

static void
token_info_warn(struct parser_params *p, const char *token, token_info *ptinfo_beg, int same, const YYLTYPE *loc)
{
    token_info ptinfo_end_body, *ptinfo_end = &ptinfo_end_body;
    if (!p->token_info_enabled) return;
    if (!ptinfo_beg) return;
    token_info_setup(p, ptinfo_end, p->lex.pbeg, loc);
    if (ptinfo_beg->beg.lineno == ptinfo_end->beg.lineno) return; /* ignore one-line block */
    if (ptinfo_beg->nonspc || ptinfo_end->nonspc) return; /* ignore keyword in the middle of a line */
    if (ptinfo_beg->indent == ptinfo_end->indent) return; /* the indents are matched */
    if (!same && ptinfo_beg->indent < ptinfo_end->indent) return;
    rb_warn3L(ptinfo_end->beg.lineno,
              "mismatched indentations at '%s' with '%s' at %d",
              WARN_S(token), WARN_S(ptinfo_beg->token), WARN_I(ptinfo_beg->beg.lineno));
}

static int
parser_precise_mbclen(struct parser_params *p, const char *ptr)
{
    int len = rb_enc_precise_mbclen(ptr, p->lex.pend, p->enc);
    if (!MBCLEN_CHARFOUND_P(len)) {
        compile_error(p, "invalid multibyte char (%s)", rb_enc_name(p->enc));
        return -1;
    }
    return len;
}


static int
parser_yyerror(struct parser_params *p, const YYLTYPE *yylloc, const char *msg)
{
    const char *pcur = 0, *ptok = 0;
    if (p->lex.lastline && yylloc->start >= p->lex.line_offset &&
        PM_LOCATION_END(yylloc) <= p->lex.line_offset + (size_t)(p->lex.pend - p->lex.pbeg)) {
        pcur = p->lex.pcur;
        ptok = p->lex.ptok;
        p->lex.ptok = p->lex.pbeg + (yylloc->start - p->lex.line_offset);
        p->lex.pcur = p->lex.ptok + yylloc->length;
    }
    parser_yyerror0(p, msg);
    if (pcur) {
        p->lex.ptok = ptok;
        p->lex.pcur = pcur;
    }
    return 0;
}

static int
parser_yyerror0(struct parser_params *p, const char *msg)
{
#ifdef RIPPER
    dispatch1(parse_error, rb_str_new_cstr(msg));
    p->error_p = true;
#else
    parse3_compile_error(p, "%s", msg);
#endif
    return 0;
}

static inline void
parser_show_error_line(struct parser_params *p, const YYLTYPE *yylloc)
{
}

static struct vtable *
vtable_alloc_gen(struct parser_params *p, int line, struct vtable *prev)
{
    struct vtable *tbl = ALLOC(struct vtable);
    tbl->pos = 0;
    tbl->capa = 8;
    tbl->tbl = ALLOC_N(ID, tbl->capa);
    tbl->prev = prev;
    return tbl;
}
#define vtable_alloc(prev) vtable_alloc_gen(p, __LINE__, prev)

static void
vtable_free_gen(struct parser_params *p, int line, const char *name,
                struct vtable *tbl)
{
    if (!DVARS_TERMINAL_P(tbl)) {
        if (tbl->tbl) {
            ruby_xfree_sized(tbl->tbl, tbl->capa * sizeof(ID));
        }
        ruby_xfree_sized(tbl, sizeof(*tbl));
    }
}
#define vtable_free(tbl) vtable_free_gen(p, __LINE__, #tbl, tbl)

static void
vtable_add_gen(struct parser_params *p, int line, const char *name,
               struct vtable *tbl, ID id)
{
    if (DVARS_TERMINAL_P(tbl)) {
        parse3_fatal(p, "vtable_add: vtable is not allocated (%p)", (void *)tbl);
        return;
    }
    if (tbl->pos == tbl->capa) {
        tbl->capa = tbl->capa * 2;
        SIZED_REALLOC_N(tbl->tbl, ID, tbl->capa, tbl->pos);
    }
    tbl->tbl[tbl->pos++] = id;
}
#define vtable_add(tbl, id) vtable_add_gen(p, __LINE__, #tbl, tbl, id)

#define vtable_pop(tbl, n) vtable_pop_gen(p, __LINE__, #tbl, tbl, n)

static int
vtable_included(const struct vtable * tbl, ID id)
{
    int i;

    if (!DVARS_TERMINAL_P(tbl)) {
        for (i = 0; i < tbl->pos; i++) {
            if (tbl->tbl[i] == id) {
                return i+1;
            }
        }
    }
    return 0;
}

static void parser_prepare(struct parser_params *p);

static int
e_option_supplied(struct parser_params *p)
{
    return strcmp(p->ruby_sourcefile, "-e") == 0;
}


static rb_encoding *
must_be_ascii_compatible(struct parser_params *p, rb_parser_string_t *s)
{
    rb_encoding *enc = rb_parser_str_get_encoding(s);
    if (!rb_enc_asciicompat(enc)) {
        rb_raise(rb_eArgError, "invalid source encoding");
    }
    return enc;
}

static rb_parser_string_t *
lex_getline(struct parser_params *p)
{
    rb_parser_string_t *line = (*p->lex.gets)(p, p->lex.input, p->line_count);
    if (!line) return 0;
#ifdef RIPPER
    struct parse3_data *q = p->prism;
    long offset = RSTRING_LEN(q->source);
    if ((uint64_t)offset + line->len > UINT32_MAX) rb_raise(rb_eArgError, "parse3.y: source is too large");
    rb_str_cat(q->source, line->ptr, line->len);
    p->lex.next_line_offset = (uint32_t)offset;
    q->parser->start = (const uint8_t *)RSTRING_PTR(q->source);
    q->parser->end = q->parser->source_end = q->parser->start + RSTRING_LEN(q->source);
    for (long i = 0; i < line->len; i++) {
        if (line->ptr[i] == '\n') pm_line_offset_list_append(&q->parser->metadata_arena, &q->parser->line_offsets, (uint32_t)(offset + i + 1));
    }
#endif
    p->line_count++;
    rb_source_hash_update(&p->source_hash, (const uint8_t *)line->ptr, (size_t)line->len);
    string_buffer_append(p, line);
    must_be_ascii_compatible(p, line);
    return line;
}


#define STR_FUNC_ESCAPE 0x01
#define STR_FUNC_EXPAND 0x02
#define STR_FUNC_REGEXP 0x04
#define STR_FUNC_QWORDS 0x08
#define STR_FUNC_SYMBOL 0x10
#define STR_FUNC_INDENT 0x20
#define STR_FUNC_LABEL  0x40
#define STR_FUNC_LIST   0x4000
#define STR_FUNC_TERM   0x8000

enum string_type {
    str_label  = STR_FUNC_LABEL,
    str_squote = (0),
    str_dquote = (STR_FUNC_EXPAND),
    str_xquote = (STR_FUNC_EXPAND),
    str_regexp = (STR_FUNC_REGEXP|STR_FUNC_ESCAPE|STR_FUNC_EXPAND),
    str_sword  = (STR_FUNC_QWORDS|STR_FUNC_LIST),
    str_dword  = (STR_FUNC_QWORDS|STR_FUNC_EXPAND|STR_FUNC_LIST),
    str_ssym   = (STR_FUNC_SYMBOL),
    str_dsym   = (STR_FUNC_SYMBOL|STR_FUNC_EXPAND)
};

static rb_parser_string_t *
parser_str_new(struct parser_params *p, const char *ptr, rb_len_t len, rb_encoding *enc, int func, rb_encoding *enc0)
{
    rb_parser_string_t *pstr;

    pstr = rb_parser_encoding_string_new(p, ptr, len, enc);

    if (!(func & STR_FUNC_REGEXP)) {
        if (rb_parser_is_ascii_string(p, pstr)) {
        }
        else if (rb_is_usascii_enc((void *)enc0) && enc != rb_utf8_encoding()) {
            /* everything is valid in ASCII-8BIT */
            enc = rb_ascii8bit_encoding();
            PARSER_ENCODING_CODERANGE_SET(pstr, enc, RB_PARSER_ENC_CODERANGE_VALID);
        }
    }

    return pstr;
}

static int
strterm_is_heredoc(rb_strterm_t *strterm)
{
    return strterm->heredoc;
}

static rb_strterm_t *
new_string_term(struct parser_params *p)
{
    struct strterm_entry *entry = ruby_xcalloc(1, sizeof(*entry));
    entry->next = p->strterms;
    p->strterms = entry;
    return &entry->term;
}

static rb_strterm_t *
new_strterm(struct parser_params *p, int func, int term, int paren)
{
    rb_strterm_t *strterm = new_string_term(p);
    strterm->u.literal.func = func;
    strterm->u.literal.term = term;
    strterm->u.literal.paren = paren;
    return strterm;
}

static rb_strterm_t *
new_heredoc(struct parser_params *p)
{
    rb_strterm_t *strterm = new_string_term(p);
    ((struct strterm_entry *)strterm)->heredoc_line_offset =
        p->lex.line_offset - (uint32_t)(p->lex.pbeg - PARSER_STRING_PTR(p->lex.lastline));
    strterm->heredoc = true;
    return strterm;
}

#define peek(p,c) peek_n(p, (c), 0)
#define peek_n(p,c,n) (!lex_eol_n_p(p, n) && (c) == (unsigned char)(p)->lex.pcur[n])
#define peekc(p) peekc_n(p, 0)
#define peekc_n(p,n) (lex_eol_n_p(p, n) ? -1 : (unsigned char)(p)->lex.pcur[n])

#define add_delayed_token(p, tok, end) parser_add_delayed_token(p, tok, end, __LINE__)
static void
parser_add_delayed_token(struct parser_params *p, const char *tok, const char *end, int line)
{
    debug_token_line(p, "add_delayed_token", line);

    if (tok < end) {
        if (has_delayed_token(p)) {
            bool next_line = parser_string_char_at_end(p, p->delayed.token, 0) == '\n';
            int end_line = (next_line ? 1 : 0) + p->delayed.end_line;
            int end_col = (next_line ? 0 : p->delayed.end_col);
            if (end_line != p->ruby_sourceline || end_col != tok - p->lex.pbeg) {
                dispatch_delayed_token(p, tSTRING_CONTENT);
            }
        }
        if (!has_delayed_token(p)) {
            p->delayed.token = rb_parser_string_new(p, 0, 0);
            rb_parser_enc_associate(p, p->delayed.token, p->enc);
            p->delayed.location.start = cursor_offset(p, tok);
            p->delayed.beg_line = p->ruby_sourceline;
            p->delayed.beg_col = rb_len2int(tok - p->lex.pbeg);
        }
        parser_str_cat(p->delayed.token, tok, end - tok);
        p->delayed.end_line = p->ruby_sourceline;
        p->delayed.end_col = rb_len2int(end - p->lex.pbeg);
        p->delayed.location = location_span(p->delayed.location.start, cursor_offset(p, end));
        p->lex.ptok = end;
    }
}

static void
set_lastline(struct parser_params *p, rb_parser_string_t *str, uint32_t offset)
{
    p->lex.line_offset = offset;
    p->lex.pbeg = p->lex.pcur = PARSER_STRING_PTR(str);
    p->lex.pend = p->lex.pcur + PARSER_STRING_LEN(str);
    p->lex.lastline = str;
}

static int
nextline(struct parser_params *p, int set_encoding)
{
    rb_parser_string_t *str = p->lex.nextline;
    p->lex.nextline = 0;
    if (!str) {
        if (p->eofp)
            return -1;

        if (!lex_eol_ptr_p(p, p->lex.pbeg) && *(p->lex.pend-1) != '\n') {
            goto end_of_input;
        }

        if (!p->lex.input || !(str = lex_getline(p))) {
          end_of_input:
            p->eofp = 1;
            lex_goto_eol(p);
            return -1;
        }
        p->cr_seen = FALSE;
    }
    else if (str == AFTER_HEREDOC_WITHOUT_TERMINATOR) {
        /* after here-document without terminator */
        goto end_of_input;
    }
    parse3_string_boundary(p,true);
    add_delayed_token(p, p->lex.ptok, p->lex.pend);
    if (p->heredoc_end > 0) {
        p->ruby_sourceline = p->heredoc_end;
        p->heredoc_end = 0;
    }
    p->ruby_sourceline++;
    set_lastline(p, str, p->lex.next_line_offset);
    token_flush(p);
    parse3_string_boundary(p,false);
    return 0;
}

static int
parser_cr(struct parser_params *p, int c)
{
    if (peek(p, '\n')) {
        p->lex.pcur++;
        c = '\n';
    }
    return c;
}

static inline int
nextc0(struct parser_params *p, int set_encoding)
{
    int c;

    if (UNLIKELY(lex_eol_p(p) || p->eofp || p->lex.nextline > AFTER_HEREDOC_WITHOUT_TERMINATOR)) {
        if (nextline(p, set_encoding)) return -1;
    }
    c = (unsigned char)*p->lex.pcur++;
    if (UNLIKELY(c == '\r')) {
        c = parser_cr(p, c);
    }

    return c;
}
#define nextc(p) nextc0(p, TRUE)

static void
pushback(struct parser_params *p, int c)
{
    if (c == -1) return;
    p->eofp = 0;
    p->lex.pcur--;
    if (p->lex.pcur > p->lex.pbeg && p->lex.pcur[0] == '\n' && p->lex.pcur[-1] == '\r') {
        p->lex.pcur--;
    }
}

static inline bool
was_bol(struct parser_params *p)
{
    switch (p->lex.pcur - p->lex.pbeg) {
      case 1:
        return true;
      case 2:
        return *(p->lex.pcur-1) == '\n';
    }
    return false;
}

#define tokfix(p) ((p)->tokenbuf[(p)->tokidx]='\0')
#define tok(p) (p)->tokenbuf
#define toklen(p) (p)->tokidx

static int
looking_at_eol_p(struct parser_params *p)
{
    const char *ptr = p->lex.pcur;
    while (!lex_eol_ptr_p(p, ptr)) {
        int c = (unsigned char)*ptr++;
        int eol = (c == '\n' || c == '#');
        if (eol || !ISSPACE(c)) {
            return eol;
        }
    }
    return TRUE;
}

static char*
newtok(struct parser_params *p)
{
    if(p->prism){p->prism->string_segments.size = 0;p->prism->string_segment_start=UINT32_MAX;p->prism->string_lexing=false;}
    p->tokidx = 0;
    if (!p->tokenbuf) {
        p->toksiz = 60;
        p->tokenbuf = ALLOC_N(char, 60);
    }
    if (p->toksiz > 4096) {
        p->toksiz = 60;
        REALLOC_N(p->tokenbuf, char, 60);
    }
    return p->tokenbuf;
}

static char *
tokspace(struct parser_params *p, int n)
{
    p->tokidx += n;

    if (p->tokidx >= p->toksiz) {
        do {p->toksiz *= 2;} while (p->toksiz <= p->tokidx);
        REALLOC_N(p->tokenbuf, char, p->toksiz);
    }
    return &p->tokenbuf[p->tokidx-n];
}

static void
tokadd(struct parser_params *p, int c)
{
    p->tokenbuf[p->tokidx++] = (char)c;
    if (p->tokidx >= p->toksiz) {
        p->toksiz *= 2;
        REALLOC_N(p->tokenbuf, char, p->toksiz);
    }
}

static int
tok_hex(struct parser_params *p, size_t *numlen)
{
    int c;

    c = (int)ruby_scan_digits(p->lex.pcur, 2, 16, numlen, &c);
    if (!*numlen) {
        flush_string_content(p, p->enc, rb_strlen_lit("\\x"));
        yyerror0("invalid hex escape");
        dispatch_scan_event(p, tSTRING_CONTENT);
        return 0;
    }
    p->lex.pcur += *numlen;
    return c;
}

#define tokcopy(p, n) memcpy(tokspace(p, n), (p)->lex.pcur - (n), (n))

static int
escaped_control_code(int c)
{
    int c2 = 0;
    switch (c) {
      case ' ':
        c2 = 's';
        break;
      case '\n':
        c2 = 'n';
        break;
      case '\t':
        c2 = 't';
        break;
      case '\v':
        c2 = 'v';
        break;
      case '\r':
        c2 = 'r';
        break;
      case '\f':
        c2 = 'f';
        break;
    }
    return c2;
}

#define WARN_SPACE_CHAR(c, prefix) \
    rb_warn1("invalid character syntax; use "prefix"\\%c", WARN_I(c))

static int
tokadd_codepoint(struct parser_params *p, rb_encoding **encp,
                 int regexp_literal, const char *begin)
{
    const int wide = !begin;
    size_t numlen = wide ? p->lex.pend - p->lex.pcur : 4;
    int ov, codepoint = (int)ruby_scan_digits(p->lex.pcur, numlen, 16, &numlen, &ov);

    p->lex.pcur += numlen;
    if (p->lex.strterm == NULL ||
        strterm_is_heredoc(p->lex.strterm) ||
        (p->lex.strterm->u.literal.func != str_regexp)) {
        if (!begin) begin = p->lex.pcur;
        if (wide ? (numlen == 0 || numlen > 6) : (numlen < 4))  {
            flush_string_content(p, rb_utf8_encoding(), p->lex.pcur - begin);
            yyerror0("invalid Unicode escape");
            dispatch_scan_event(p, tSTRING_CONTENT);
            return wide && numlen > 0;
        }
        if (codepoint > 0x10ffff) {
            flush_string_content(p, rb_utf8_encoding(), p->lex.pcur - begin);
            yyerror0("invalid Unicode codepoint (too large)");
            dispatch_scan_event(p, tSTRING_CONTENT);
            return wide;
        }
        if ((codepoint & 0xfffff800) == 0xd800) {
            flush_string_content(p, rb_utf8_encoding(), p->lex.pcur - begin);
            yyerror0("invalid Unicode codepoint");
            dispatch_scan_event(p, tSTRING_CONTENT);
            return wide;
        }
    }
    if (regexp_literal) {
        tokcopy(p, (int)numlen);
    }
    else if (codepoint >= 0x80) {
        rb_encoding *utf8 = rb_utf8_encoding();
        if (*encp && utf8 != *encp) {
            YYLTYPE loc = RUBY_INIT_YYLLOC();
            compile_error(p, "UTF-8 mixed within %s source", rb_enc_name(*encp));
            parser_show_error_line(p, &loc);
            return wide;
        }
        *encp = utf8;
        tokaddmbc(p, codepoint, *encp);
    }
    else {
        tokadd(p, codepoint);
    }
    return TRUE;
}

static int tokadd_mbchar(struct parser_params *p, int c);

static int
tokskip_mbchar(struct parser_params *p)
{
    int len = parser_precise_mbclen(p, p->lex.pcur-1);
    if (len > 0) {
        p->lex.pcur += len - 1;
    }
    return len;
}

/* return value is for ?\u3042 */
static void
tokadd_utf8(struct parser_params *p, rb_encoding **encp,
            int term, int symbol_literal, int regexp_literal)
{
    /*
     * If `term` is not -1, then we allow multiple codepoints in \u{}
     * upto `term` byte, otherwise we're parsing a character literal.
     * And then add the codepoints to the current token.
     */
    static const char multiple_codepoints[] = "Multiple codepoints at single character literal";

    const int open_brace = '{', close_brace = '}';

    if (regexp_literal) { tokadd(p, '\\'); tokadd(p, 'u'); }

    if (peek(p, open_brace)) {  /* handle \u{...} form */
        if (regexp_literal && p->lex.strterm->u.literal.func == str_regexp) {
            /*
             * Skip parsing validation code and copy bytes as-is until term or
             * closing brace, in order to correctly handle extended regexps where
             * invalid unicode escapes are allowed in comments. The regexp parser
             * does its own validation and will catch any issues.
             */
            tokadd(p, open_brace);
            ++p->lex.pcur;
            while (!lex_eol_p(p)) {
                int c = peekc(p);
                if (c == close_brace) {
                    tokadd(p, c);
                    ++p->lex.pcur;
                    break;
                }
                else if (c == term) {
                    break;
                }
                if (c == '\\' && !lex_eol_n_p(p, 1)) {
                    tokadd(p, c);
                    c = *++p->lex.pcur;
                }
                ++p->lex.pcur;
                tokadd_mbchar(p, c);
            }
        }
        else {
            const char *second = NULL;
            int c, last = nextc(p);
            if (lex_eol_p(p)) goto unterminated;
            while (ISSPACE(c = peekc(p)) && !lex_eol_ptr_p(p, ++p->lex.pcur));
            while (c != close_brace) {
                if (c == term) goto unterminated;
                if (second == multiple_codepoints)
                    second = p->lex.pcur;
                if (regexp_literal) tokadd(p, last);
                if (!tokadd_codepoint(p, encp, regexp_literal, NULL)) {
                    break;
                }
                while (ISSPACE(c = peekc(p))) {
                    if (lex_eol_ptr_p(p, ++p->lex.pcur)) goto unterminated;
                    last = c;
                }
                if (term == -1 && !second)
                    second = multiple_codepoints;
            }

            if (c != close_brace) {
              unterminated:
                flush_string_content(p, rb_utf8_encoding(), 0);
                yyerror0("unterminated Unicode escape");
                dispatch_scan_event(p, tSTRING_CONTENT);
                return;
            }
            if (second && second != multiple_codepoints) {
                const char *pcur = p->lex.pcur;
                p->lex.pcur = second;
                dispatch_scan_event(p, tSTRING_CONTENT);
                token_flush(p);
                p->lex.pcur = pcur;
                yyerror0(multiple_codepoints);
                token_flush(p);
            }

            if (regexp_literal) tokadd(p, close_brace);
            nextc(p);
        }
    }
    else {			/* handle \uxxxx form */
        if (!tokadd_codepoint(p, encp, regexp_literal, p->lex.pcur - rb_strlen_lit("\\u"))) {
            token_flush(p);
            return;
        }
    }
}

#define ESCAPE_CONTROL 1
#define ESCAPE_META    2

static int
read_escape(struct parser_params *p, int flags, const char *begin)
{
    int c;
    size_t numlen;

    switch (c = nextc(p)) {
      case '\\':	/* Backslash */
        return c;

      case 'n':	/* newline */
        return '\n';

      case 't':	/* horizontal tab */
        return '\t';

      case 'r':	/* carriage-return */
        return '\r';

      case 'f':	/* form-feed */
        return '\f';

      case 'v':	/* vertical tab */
        return '\13';

      case 'a':	/* alarm(bell) */
        return '\007';

      case 'e':	/* escape */
        return 033;

      case '0': case '1': case '2': case '3': /* octal constant */
      case '4': case '5': case '6': case '7':
        pushback(p, c);
        int ov;
        c = (int)ruby_scan_digits(p->lex.pcur, 3, 8, &numlen, &ov);
        p->lex.pcur += numlen;
        return c;

      case 'x':	/* hex constant */
        c = tok_hex(p, &numlen);
        if (numlen == 0) return 0;
        return c;

      case 'b':	/* backspace */
        return '\010';

      case 's':	/* space */
        return ' ';

      case 'M':
        if (flags & ESCAPE_META) goto eof;
        if ((c = nextc(p)) != '-') {
            goto eof;
        }
        if ((c = nextc(p)) == '\\') {
            switch (peekc(p)) {
              case 'u': case 'U':
                nextc(p);
                goto eof;
            }
            return read_escape(p, flags|ESCAPE_META, begin) | 0x80;
        }
        else if (c == -1) goto eof;
        else if (!ISASCII(c)) {
            tokskip_mbchar(p);
            goto eof;
        }
        else {
            int c2 = escaped_control_code(c);
            if (c2) {
                if (ISCNTRL(c) || !(flags & ESCAPE_CONTROL)) {
                    WARN_SPACE_CHAR(c2, "\\M-");
                }
                else {
                    WARN_SPACE_CHAR(c2, "\\C-\\M-");
                }
            }
            else if (ISCNTRL(c)) goto eof;
            return ((c & 0xff) | 0x80);
        }

      case 'C':
        if ((c = nextc(p)) != '-') {
            goto eof;
        }
      case 'c':
        if (flags & ESCAPE_CONTROL) goto eof;
        if ((c = nextc(p))== '\\') {
            switch (peekc(p)) {
              case 'u': case 'U':
                nextc(p);
                goto eof;
            }
            c = read_escape(p, flags|ESCAPE_CONTROL, begin);
        }
        else if (c == '?')
            return 0177;
        else if (c == -1) goto eof;
        else if (!ISASCII(c)) {
            tokskip_mbchar(p);
            goto eof;
        }
        else {
            int c2 = escaped_control_code(c);
            if (c2) {
                if (ISCNTRL(c)) {
                    if (flags & ESCAPE_META) {
                        WARN_SPACE_CHAR(c2, "\\M-");
                    }
                    else {
                        WARN_SPACE_CHAR(c2, "");
                    }
                }
                else {
                    if (flags & ESCAPE_META) {
                        WARN_SPACE_CHAR(c2, "\\M-\\C-");
                    }
                    else {
                        WARN_SPACE_CHAR(c2, "\\C-");
                    }
                }
            }
            else if (ISCNTRL(c)) goto eof;
        }
        return c & 0x9f;

      eof:
      case -1:
        flush_string_content(p, p->enc, p->lex.pcur - begin);
        yyerror0("Invalid escape character syntax");
        dispatch_scan_event(p, tSTRING_CONTENT);
        return '\0';

      default:
        if (!ISASCII(c)) {
            tokskip_mbchar(p);
            goto eof;
        }
        return c;
    }
}

static void
tokaddmbc(struct parser_params *p, int c, rb_encoding *enc)
{
    int len = rb_enc_codelen(c, enc);
    rb_enc_mbcput(c, tokspace(p, len), enc);
}

static int
tokadd_escape(struct parser_params *p)
{
    int c;
    size_t numlen;
    const char *begin = p->lex.pcur;

    switch (c = nextc(p)) {
      case '\n':
        return 0;		/* just ignore */

      case '0': case '1': case '2': case '3': /* octal constant */
      case '4': case '5': case '6': case '7':
        {
            int ov;
            ruby_scan_digits(--p->lex.pcur, 3, 8, &numlen, &ov);
            if (numlen == 0) goto eof;
            p->lex.pcur += numlen;
            tokcopy(p, (int)numlen + 1);
        }
        return 0;

      case 'x':	/* hex constant */
        {
            tok_hex(p, &numlen);
            if (numlen == 0) return -1;
            tokcopy(p, (int)numlen + 2);
        }
        return 0;

      eof:
      case -1:
        flush_string_content(p, p->enc, p->lex.pcur - begin);
        yyerror0("Invalid escape character syntax");
        token_flush(p);
        return -1;

      default:
        tokadd(p, '\\');
        tokadd(p, c);
    }
    return 0;
}

static int
char_to_option(int c)
{
    int val;

    switch (c) {
      case 'i':
        val = RE_ONIG_OPTION_IGNORECASE;
        break;
      case 'x':
        val = RE_ONIG_OPTION_EXTEND;
        break;
      case 'm':
        val = RE_ONIG_OPTION_MULTILINE;
        break;
      default:
        val = 0;
        break;
    }
    return val;
}

#define ARG_ENCODING_FIXED   16
#define ARG_ENCODING_NONE    32
#define ENC_ASCII8BIT   1
#define ENC_EUC_JP      2
#define ENC_Windows_31J 3
#define ENC_UTF8        4

static int
char_to_option_kcode(int c, int *option, int *kcode)
{
    *option = 0;

    switch (c) {
      case 'n':
        *kcode = ENC_ASCII8BIT;
        return (*option = ARG_ENCODING_NONE);
      case 'e':
        *kcode = ENC_EUC_JP;
        break;
      case 's':
        *kcode = ENC_Windows_31J;
        break;
      case 'u':
        *kcode = ENC_UTF8;
        break;
      default:
        *kcode = -1;
        return (*option = char_to_option(c));
    }
    *option = ARG_ENCODING_FIXED;
    return 1;
}

static int
regx_options(struct parser_params *p)
{
    int kcode = 0;
    int kopt = 0;
    int options = 0;
    int c, opt, kc;

    newtok(p);
    while (c = nextc(p), ISALPHA(c)) {
        if (c == 'o') {
            options |= RE_OPTION_ONCE;
        }
        else if (char_to_option_kcode(c, &opt, &kc)) {
            if (kc >= 0) {
                if (kc != ENC_ASCII8BIT) kcode = c;
                kopt = opt;
            }
            else {
                options |= opt;
            }
        }
        else {
            tokadd(p, c);
        }
    }
    options |= kopt;
    pushback(p, c);
    if (toklen(p)) {
        YYLTYPE loc = RUBY_INIT_YYLLOC();
        tokfix(p);
        compile_error(p, "unknown regexp option%s - %*s",
                      toklen(p) > 1 ? "s" : "", toklen(p), tok(p));
        parser_show_error_line(p, &loc);
    }
    return options | RE_OPTION_ENCODING(kcode);
}

static int
tokadd_mbchar(struct parser_params *p, int c)
{
    int len = parser_precise_mbclen(p, p->lex.pcur-1);
    if (len < 0) return -1;
    tokadd(p, c);
    p->lex.pcur += --len;
    if (len > 0) tokcopy(p, len);
    return c;
}

static inline int
simple_re_meta(int c)
{
    switch (c) {
      case '$': case '*': case '+': case '.':
      case '?': case '^': case '|':
      case ')': case ']': case '}': case '>':
        return TRUE;
      default:
        return FALSE;
    }
}

static int
parser_update_heredoc_indent(struct parser_params *p, int c)
{
    if (p->heredoc_line_indent == -1) {
        if (c == '\n') p->heredoc_line_indent = 0;
    }
    else {
        if (c == ' ') {
            p->heredoc_line_indent++;
            return TRUE;
        }
        else if (c == '\t') {
            int w = (p->heredoc_line_indent / TAB_WIDTH) + 1;
            p->heredoc_line_indent = w * TAB_WIDTH;
            return TRUE;
        }
        else if (c != '\n') {
            if (p->heredoc_indent > p->heredoc_line_indent) {
                p->heredoc_indent = p->heredoc_line_indent;
            }
            p->heredoc_line_indent = -1;
        }
        else {
            /* Whitespace only line has no indentation */
            p->heredoc_line_indent = 0;
        }
    }
    return FALSE;
}

static void parser_mixed_error(struct parser_params *p, rb_encoding *enc1, rb_encoding *enc2);
static void
parser_mixed_error(struct parser_params *p, rb_encoding *enc1, rb_encoding *enc2)
{
    YYLTYPE loc = RUBY_INIT_YYLLOC();
    const char *n1 = rb_enc_name(enc1), *n2 = rb_enc_name(enc2);
    compile_error(p, "%s mixed within %s source", n1, n2);
    parser_show_error_line(p, &loc);
}

static void parser_mixed_escape(struct parser_params *p, const char *beg, rb_encoding *enc1, rb_encoding *enc2);
static void
parser_mixed_escape(struct parser_params *p, const char *beg, rb_encoding *enc1, rb_encoding *enc2)
{
    const char *pos = p->lex.pcur;
    p->lex.pcur = beg;
    parser_mixed_error(p, enc1, enc2);
    p->lex.pcur = pos;
}

static inline char
nibble_char_upper(unsigned int c)
{
    c &= 0xf;
    return c + (c < 10 ? '0' : 'A' - 10);
}

static int
tokadd_string(struct parser_params *p,
              int func, int term, int paren, long *nest,
              rb_encoding **encp, rb_encoding **enc)
{
    int c;
    bool erred = false;
    parse3_string_begin(p);

#define mixed_error(enc1, enc2) \
    (void)(erred || (parser_mixed_error(p, enc1, enc2), erred = true))
#define mixed_escape(beg, enc1, enc2) \
    (void)(erred || (parser_mixed_escape(p, beg, enc1, enc2), erred = true))

    while ((c = nextc(p)) != -1) {
        if (p->heredoc_indent > 0) {
            parser_update_heredoc_indent(p, c);
        }

        if (paren && c == paren) {
            ++*nest;
        }
        else if (c == term) {
            if (!nest || !*nest) {
                pushback(p, c);
                break;
            }
            --*nest;
        }
        else if ((func & STR_FUNC_EXPAND) && c == '#' && parser_variable_name_p(p)) {
            pushback(p, c);
            break;
        }
        else if (c == '\\') {
            c = nextc(p);
            switch (c) {
              case '\n':
                if (func & STR_FUNC_QWORDS) break;
                if (func & STR_FUNC_EXPAND) {
                    if (!(func & STR_FUNC_INDENT) || (p->heredoc_indent < 0))
                        continue;
                    if (c == term) {
                        c = '\\';
                        goto terminate;
                    }
                }
                tokadd(p, '\\');
                break;

              case '\\':
                if (func & STR_FUNC_ESCAPE) tokadd(p, c);
                break;

              case 'u':
                if ((func & STR_FUNC_EXPAND) == 0) {
                    tokadd(p, '\\');
                    break;
                }
                tokadd_utf8(p, enc, term,
                            func & STR_FUNC_SYMBOL,
                            func & STR_FUNC_REGEXP);
                continue;

              default:
                if (c == -1) return -1;
                if (!ISASCII(c)) {
                    if ((func & STR_FUNC_EXPAND) == 0) tokadd(p, '\\');
                    goto non_ascii;
                }
                if (func & STR_FUNC_REGEXP) {
                    switch (c) {
                      case 'c':
                      case 'C':
                      case 'M': {
                        pushback(p, c);
                        c = read_escape(p, 0, p->lex.pcur - 1);

                        char *t = tokspace(p, rb_strlen_lit("\\x00"));
                        *t++ = '\\';
                        *t++ = 'x';
                        *t++ = nibble_char_upper(c >> 4);
                        *t++ = nibble_char_upper(c);
                        continue;
                      }
                    }

                    if (c == term && !simple_re_meta(c)) {
                        tokadd(p, c);
                        continue;
                    }
                    pushback(p, c);
                    if ((c = tokadd_escape(p)) < 0)
                        return -1;
                    if (*enc && *enc != *encp) {
                        mixed_escape(p->lex.ptok+2, *enc, *encp);
                    }
                    continue;
                }
                else if (func & STR_FUNC_EXPAND) {
                    pushback(p, c);
                    if (func & STR_FUNC_ESCAPE) tokadd(p, '\\');
                    c = read_escape(p, 0, p->lex.pcur - 1);
                }
                else if ((func & STR_FUNC_QWORDS) && ISSPACE(c)) {
                    /* ignore backslashed spaces in %w */
                }
                else if (c != term && !(paren && c == paren)) {
                    tokadd(p, '\\');
                    pushback(p, c);
                    continue;
                }
            }
        }
        else if (!parser_isascii(p)) {
          non_ascii:
            if (!*enc) {
                *enc = *encp;
            }
            else if (*enc != *encp) {
                mixed_error(*enc, *encp);
                continue;
            }
            if (tokadd_mbchar(p, c) == -1) return -1;
            continue;
        }
        else if ((func & STR_FUNC_QWORDS) && ISSPACE(c)) {
            pushback(p, c);
            break;
        }
        if (c & 0x80) {
            if (!*enc) {
                *enc = *encp;
            }
            else if (*enc != *encp) {
                mixed_error(*enc, *encp);
                continue;
            }
        }
        tokadd(p, c);
    }
  terminate:
    p->prism->string_lexing = false;
    if (*enc) *encp = *enc;
    return c;
}

#define NEW_STRTERM(func, term, paren) new_strterm(p, func, term, paren)

static void
flush_string_content(struct parser_params *p, rb_encoding *enc, size_t back)
{
    p->lex.pcur -= back;
    if (has_delayed_token(p)) {
        bool newline = parser_string_char_at_end(p, p->delayed.token, 0) == '\n';
        if (p->delayed.end_line + newline != p->ruby_sourceline ||
            (newline ? 0 : p->delayed.end_col) != p->lex.ptok - p->lex.pbeg) {
            dispatch_delayed_token(p, tSTRING_CONTENT);
        }
    }
    if (has_delayed_token(p)) {
        ptrdiff_t len = p->lex.pcur - p->lex.ptok;
        if (len > 0) {
            rb_parser_enc_str_buf_cat(p, p->delayed.token, p->lex.ptok, len, enc);
            p->delayed.end_line = p->ruby_sourceline;
            p->delayed.end_col = rb_len2int(p->lex.pcur - p->lex.pbeg);
            p->delayed.location = location_span(p->delayed.location.start, cursor_offset(p, p->lex.pcur));
        }
        dispatch_delayed_token(p, tSTRING_CONTENT);
        p->lex.ptok = p->lex.pcur;
    }
    dispatch_scan_event(p, tSTRING_CONTENT);
    p->lex.pcur += back;
}

/* this can be shared with ripper, since it's independent from struct
 * parser_params. */

static enum yytokentype
parser_peek_variable_name(struct parser_params *p)
{
    enum yytokentype t = parser_variable_name_p(p);
    if (t == tSTRING_DBEG) {
        p->lex.pcur++;
        p->command_start = TRUE;
        yylval.state = p->lex.state;
    }
    return t;
}

static enum yytokentype
parser_variable_name_p(const struct parser_params *p)
{
    int c;
    const char *ptr = p->lex.pcur;

    if (lex_eol_ptr_n_p(p, ptr, 1)) return 0;
    c = *ptr++;
    switch (c) {
      case '$':
        if ((c = *ptr) == '-') {
            if (lex_eol_ptr_p(p, ++ptr)) return 0;
            c = *ptr;
        }
        else if (is_global_name_punct(c) || ISDIGIT(c)) {
            return tSTRING_DVAR;
        }
        break;
      case '@':
        if ((c = *ptr) == '@') {
            if (lex_eol_ptr_p(p, ++ptr)) return 0;
            c = *ptr;
        }
        break;
      case '{':
        return tSTRING_DBEG;
      default:
        return 0;
    }
    if (!ISASCII(c) || c == '_' || ISALPHA(c))
        return tSTRING_DVAR;
    return 0;
}

#define IS_ARG() IS_lex_state(EXPR_ARG_ANY)
#define IS_END() IS_lex_state(EXPR_END_ANY)
#define IS_BEG() (IS_lex_state(EXPR_BEG_ANY) || IS_lex_state_all(EXPR_ARG|EXPR_LABELED))
#define IS_SPCARG(c) (IS_ARG() && space_seen && !ISSPACE(c))
#define IS_LABEL_POSSIBLE() (\
        (IS_lex_state(EXPR_LABEL|EXPR_ENDFN) && !cmd_state) || \
        IS_ARG())
#define IS_LABEL_SUFFIX(n) (peek_n(p, ':',(n)) && !peek_n(p, ':', (n)+1))
#define IS_AFTER_OPERATOR() IS_lex_state(EXPR_FNAME | EXPR_DOT)

static inline enum yytokentype
parser_string_term(struct parser_params *p, int func)
{
    p->lex.strterm = 0;
    if (func & STR_FUNC_REGEXP) {
        set_yylval_num(regx_options(p));
        dispatch_scan_event(p, tREGEXP_END);
        SET_LEX_STATE(EXPR_END);
        return tREGEXP_END;
    }
    if ((func & STR_FUNC_LABEL) && IS_LABEL_SUFFIX(0)) {
        nextc(p);
        SET_LEX_STATE(EXPR_ARG|EXPR_LABELED);
        return tLABEL_END;
    }
    SET_LEX_STATE(EXPR_END);
    return tSTRING_END;
}

static enum yytokentype
parse_string(struct parser_params *p, rb_strterm_literal_t *quote)
{
    int func = quote->func;
    int term = quote->term;
    int paren = quote->paren;
    int c, space = 0;
    rb_encoding *enc = p->enc;
    rb_encoding *base_enc = 0;
    rb_parser_string_t *lit;

    if (func & STR_FUNC_TERM) {
        if (func & STR_FUNC_QWORDS) nextc(p); /* delayed term */
        SET_LEX_STATE(EXPR_END);
        /* String terminators are owned by the parser. */
        p->lex.strterm = 0;
        return func & STR_FUNC_REGEXP ? tREGEXP_END : tSTRING_END;
    }
    c = nextc(p);
    if ((func & STR_FUNC_QWORDS) && ISSPACE(c)) {
        while (c != '\n' && ISSPACE(c = nextc(p)));
        space = 1;
    }
    if (func & STR_FUNC_LIST) {
        quote->func &= ~STR_FUNC_LIST;
        space = 1;
    }
    if (c == term && !quote->nest) {
        if (func & STR_FUNC_QWORDS) {
            quote->func |= STR_FUNC_TERM;
            pushback(p, c); /* dispatch the term at tSTRING_END */
            add_delayed_token(p, p->lex.ptok, p->lex.pcur);
            return ' ';
        }
        return parser_string_term(p, func);
    }
    if (space) {
        if (!ISSPACE(c)) pushback(p, c);
        add_delayed_token(p, p->lex.ptok, p->lex.pcur);
        return ' ';
    }
    newtok(p);
    if ((func & STR_FUNC_EXPAND) && c == '#') {
        enum yytokentype t = parser_peek_variable_name(p);
        if (t) return t;
        tokadd(p, '#');
        c = nextc(p);
    }
    pushback(p, c);
    if (tokadd_string(p, func, term, paren, &quote->nest,
                      &enc, &base_enc) == -1) {
        if (p->eofp) {
#ifndef RIPPER
# define unterminated_literal(mesg) yyerror0(mesg)
#else
# define unterminated_literal(mesg) compile_error(p, mesg)
#endif
            literal_flush(p, p->lex.pcur);
#ifndef RIPPER
            p->lex.ptok = p->lex.pcur;
#endif
            if (func & STR_FUNC_QWORDS) {
                /* no content to add, bailing out here */
                unterminated_literal("unterminated list meets end of file");
                /* String terminators are owned by the parser. */
                p->lex.strterm = 0;
                return tSTRING_END;
            }
            if (func & STR_FUNC_REGEXP) {
                unterminated_literal("unterminated regexp meets end of file");
            }
            else {
                unterminated_literal("unterminated string meets end of file");
            }
            quote->func |= STR_FUNC_TERM;
        }
    }

    tokfix(p);
    lit = STR_NEW3(tok(p), toklen(p), enc, func);
    set_yylval_str(lit);
    flush_string_content(p, enc, 0);

    return tSTRING_CONTENT;
}

static enum yytokentype
heredoc_identifier(struct parser_params *p)
{
    /*
     * term_len is length of `<<"END"` except `END`,
     * in this case term_len is 4 (<, <, " and ").
     */
    rb_len_t len, offset = p->lex.pcur - p->lex.pbeg;
    int c = nextc(p), term, func = 0, quote = 0;
    enum yytokentype token = tSTRING_BEG;
    int indent = 0;

    if (c == '-') {
        c = nextc(p);
        func = STR_FUNC_INDENT;
        offset++;
    }
    else if (c == '~') {
        c = nextc(p);
        func = STR_FUNC_INDENT;
        offset++;
        indent = INT_MAX;
    }
    switch (c) {
      case '\'':
        func |= str_squote; goto quoted;
      case '"':
        func |= str_dquote; goto quoted;
      case '`':
        token = tXSTRING_BEG;
        func |= str_xquote; goto quoted;

      quoted:
        quote++;
        offset++;
        term = c;
        len = 0;
        while ((c = nextc(p)) != term) {
            if (c == -1 || c == '\r' || c == '\n') {
                yyerror0("unterminated here document identifier");
                return -1;
            }
        }
        break;

      default:
        if (!parser_is_identchar(p)) {
            pushback(p, c);
            if (func & STR_FUNC_INDENT) {
                pushback(p, indent > 0 ? '~' : '-');
            }
            return 0;
        }
        func |= str_dquote;
        do {
            int n = parser_precise_mbclen(p, p->lex.pcur-1);
            if (n < 0) return 0;
            p->lex.pcur += --n;
        } while ((c = nextc(p)) != -1 && parser_is_identchar(p));
        pushback(p, c);
        break;
    }

    len = p->lex.pcur - (p->lex.pbeg + offset) - quote;
    if ((rb_ulen_t)len >= HERETERM_LENGTH_MAX)
        yyerror0("too long here document identifier");
    dispatch_scan_event(p, tHEREDOC_BEG);
    lex_goto_eol(p);

    p->lex.strterm = new_heredoc(p);
    rb_strterm_heredoc_t *here = &p->lex.strterm->u.heredoc;
    here->offset = offset + (p->lex.pbeg - PARSER_STRING_PTR(p->lex.lastline));
    here->sourceline = p->ruby_sourceline;
    here->length = (unsigned)len;
    here->quote = quote;
    here->func = func;
    here->lastline = p->lex.lastline;

    token_flush(p);
    p->heredoc_indent = indent;
    p->heredoc_line_indent = 0;
    return token;
}

static void
heredoc_restore(struct parser_params *p, rb_strterm_heredoc_t *here)
{
    rb_parser_string_t *line;
    rb_strterm_t *term = p->lex.strterm;

    p->lex.strterm = 0;
    line = here->lastline;
    p->lex.lastline = line;
    p->lex.line_offset = ((struct strterm_entry *)term)->heredoc_line_offset;
    p->lex.pbeg = PARSER_STRING_PTR(line);
    p->lex.pend = p->lex.pbeg + PARSER_STRING_LEN(line);
    p->lex.pcur = p->lex.pbeg + here->offset + here->length + here->quote;
    p->lex.ptok = p->lex.pbeg + here->offset - here->quote;
    p->heredoc_end = p->ruby_sourceline;
    p->ruby_sourceline = (int)here->sourceline;
    if (p->eofp) p->lex.nextline = AFTER_HEREDOC_WITHOUT_TERMINATOR;
    p->eofp = 0;
    (void)term;
}

static int
dedent_string_column(const char *str, rb_len_t len, int width)
{
    int i, col = 0;

    for (i = 0; i < len && col < width; i++) {
        if (str[i] == ' ') {
            col++;
        }
        else if (str[i] == '\t') {
            int n = TAB_WIDTH * (col / TAB_WIDTH + 1);
            if (n > width) break;
            col = n;
        }
        else {
            break;
        }
    }

    return i;
}

static int
dedent_string(struct parser_params *p, rb_parser_string_t *string, int width)
{
    char *str;
    rb_len_t len;
    int i;

    len = PARSER_STRING_LEN(string);
    str = PARSER_STRING_PTR(string);

    i = dedent_string_column(str, len, width);
    if (!i) return 0;

    rb_parser_str_modify(string);
    str = PARSER_STRING_PTR(string);
    if (PARSER_STRING_LEN(string) != len)
        rb_fatal("literal string changed: %s", PARSER_STRING_PTR(string));
    MEMMOVE(str, str + i, char, len - i);
    rb_parser_str_set_len(p, string, len - i);
    return i;
}

struct p3_indent_width {
    struct parse3_data *data;
    int width;
};

static pm_visit_result_t
p3_indent_source(const pm_node_t *node, void *opaque)
{
    struct p3_indent_width *state = opaque;
    const char *source = RSTRING_PTR(state->data->source);
    uint32_t size = (uint32_t)RSTRING_LEN(state->data->source);
    if (node->type == PM_EMBEDDED_STATEMENTS_NODE || node->type == PM_EMBEDDED_VARIABLE_NODE) {
        uint32_t start = node->location.start;
        if (start == 0 || source[start - 1] == '\n')
            state->width = 0;
        return PM_VISIT_SKIP;
    }
    if (node->type != PM_STRING_NODE)
        return PM_VISIT_DESCEND;
    const pm_string_node_t *string = (const pm_string_node_t *)node;
    uint32_t start = string->content_loc.start, end = start + string->content_loc.length;
    if (end > size)
        end = size;
    while (start < end) {
        if (start == 0 || source[start - 1] == '\n') {
            uint32_t cursor = start;
            int column = 0;
            while (cursor < size) {
                if (source[cursor] == ' ')
                    column++;
                else if (source[cursor] == '\t')
                    column = (column / 8 + 1) * 8;
                else
                    break;
                cursor++;
            }
            if (cursor < size && source[cursor] != '\n' && source[cursor] != '\r' && column < state->width)
                state->width = column;
        }
        const char *newline = memchr(source + start, '\n', end - start);
        if (!newline)
            break;
        start = (uint32_t)(newline - source) + 1;
    }
    return PM_VISIT_SKIP;
}

static void
p3_dedent_text(struct parse3_data *q, pm_node_t *node, int width)
{
    if (node->type != PM_STRING_NODE)
        return;
    pm_string_node_t *string = (pm_string_node_t *)node;
    uint32_t start = string->content_loc.start;
    if (start && RSTRING_PTR(q->source)[start - 1] != '\n')
        return;
    const uint8_t *source = pm_string_source(&string->unescaped);
    size_t size = pm_string_length(&string->unescaped), offset = 0;
    int column = 0;
    while (offset < size) {
        if (source[offset] == ' ' && column < width) {
            column++;
            offset++;
        }
        else if (source[offset] == '\t' && (column / 8 + 1) * 8 <= width) {
            column = (column / 8 + 1) * 8;
            offset++;
        }
        else
            break;
    }
    pm_string_init(&string->unescaped, source + offset, size - offset);
}

static pm_visit_result_t
p3_dedent_physical(const pm_node_t *raw, void *opaque)
{
    struct p3_indent_width *state = opaque;
    pm_node_t *node = (pm_node_t *)raw;
    if (node->type == PM_EMBEDDED_STATEMENTS_NODE || node->type == PM_EMBEDDED_VARIABLE_NODE)
        return PM_VISIT_SKIP;
    if (node->type == PM_STRING_NODE) {
        p3_dedent_text(state->data, node, state->width);
        return PM_VISIT_SKIP;
    }
    return PM_VISIT_DESCEND;
}

static void
heredoc_dedent_discard_empty_parts(struct parse3_data *q, pm_node_list_t *parts)
{
    uint32_t count = 0;
    for (uint32_t i = 0; i < parts->size; i++) {
        pm_node_t *part = parts->nodes[i];
        if (part->type == PM_STRING_NODE &&
            !pm_string_length(&((pm_string_node_t *)part)->unescaped)) {
            pm_location_t raw = ((pm_string_node_t *)part)->content_loc;
            if (!memchr(RSTRING_PTR(q->source) + raw.start, '\\', raw.length))
                continue;
        }
        parts->nodes[count++] = part;
    }
    parts->size = count;
}

static pm_node_t *
heredoc_dedent(struct parser_params *p, pm_node_t *string, int indent, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_node_t *root = string;
    if (!root)
        return string;
    pm_node_t marker = {0};
    marker.location = loc;
    pm_location_t opening = {0}, closing = {0};
    p3_string_bounds(q, &marker, &opening, &closing);
    bool squiggly = opening.length >= 3 && memcmp(RSTRING_PTR(q->source) + opening.start, "<<~", 3) == 0;
    if (squiggly) {
        struct p3_indent_width state = {q, INT_MAX};
        pm_visit_node(root, p3_indent_source, &state);
        pm_visit_node(root, p3_dedent_physical, &state);
        if (root->type == PM_INTERPOLATED_STRING_NODE) {
            pm_node_list_t *parts = &((pm_interpolated_string_node_t *)root)->parts;
            if (parts->size > 1)
                root->flags |= PM_INTERPOLATED_STRING_NODE_FLAGS_DEDENTED;
            else
                heredoc_dedent_discard_empty_parts(q, parts);
        }
    }
    return string;
}

static int
whole_match_p(struct parser_params *p, const char *eos, long len, int indent)
{
    const char *beg = p->lex.pbeg;
    const char *ptr = p->lex.pend;

    if (ptr - beg < len) return FALSE;
    if (ptr > beg && ptr[-1] == '\n') {
        if (--ptr > beg && ptr[-1] == '\r') --ptr;
        if (ptr - beg < len) return FALSE;
    }
    if (strncmp(eos, ptr -= len, len)) return FALSE;
    if (indent) {
        while (beg < ptr && ISSPACE(*beg)) beg++;
    }
    return beg == ptr;
}

static int
word_match_p(struct parser_params *p, const char *word, long len)
{
    if (strncmp(p->lex.pcur, word, len)) return 0;
    if (lex_eol_n_p(p, len)) return 1;
    int c = (unsigned char)p->lex.pcur[len];
    if (ISSPACE(c)) return 1;
    switch (c) {
      case '\0': case '\004': case '\032': return 1;
    }
    return 0;
}

#define NUM_SUFFIX_R   (1<<0)
#define NUM_SUFFIX_I   (1<<1)
#define NUM_SUFFIX_ALL 3

static int
number_literal_suffix(struct parser_params *p, int mask)
{
    int c, result = 0;
    const char *lastp = p->lex.pcur;

    while ((c = nextc(p)) != -1) {
        if ((mask & NUM_SUFFIX_I) && c == 'i') {
            result |= (mask & NUM_SUFFIX_I);
            mask &= ~NUM_SUFFIX_I;
            /* r after i, rational of complex is disallowed */
            mask &= ~NUM_SUFFIX_R;
            continue;
        }
        if ((mask & NUM_SUFFIX_R) && c == 'r') {
            result |= (mask & NUM_SUFFIX_R);
            mask &= ~NUM_SUFFIX_R;
            continue;
        }
        if (!ISASCII(c) || ISALPHA(c) || c == '_') {
            p->lex.pcur = lastp;
            return 0;
        }
        pushback(p, c);
        break;
    }
    return result;
}

static enum yytokentype
set_number_literal(struct parser_params *p, enum yytokentype type, int suffix, int base, int seen_point)
{
    enum rb_numeric_type numeric_type = integer_literal;

    if (type == tFLOAT) {
        numeric_type = float_literal;
    }

    if (suffix & NUM_SUFFIX_R) {
        type = tRATIONAL;
        numeric_type = rational_literal;
    }
    if (suffix & NUM_SUFFIX_I) {
        type = tIMAGINARY;
    }

    set_parser_s_value(p3_from_node(new_number_literal(p, type, base, seen_point, numeric_type)));
    SET_LEX_STATE(EXPR_END);
    return type;
}

#define dispatch_heredoc_end(p) parser_dispatch_heredoc_end(p, __LINE__)
static void
parser_dispatch_heredoc_end(struct parser_params *p, int line)
{
    if (has_delayed_token(p))
        dispatch_delayed_token(p, tSTRING_CONTENT);

    p3_value_t str = p3_text_encoded(p->prism, p->lex.ptok, p->lex.pend - p->lex.ptok, p->enc);
    RUBY_SET_YYLLOC_OF_HEREDOC_END(*p->yylloc);
    parse3_scan(p, tHEREDOC_END, str);

    RUBY_SET_YYLLOC_FROM_STRTERM_HEREDOC(*p->yylloc);
    lex_goto_eol(p);
    token_flush(p);
}

static enum yytokentype
here_document(struct parser_params *p, rb_strterm_heredoc_t *here)
{
    parse3_heredoc_start(p,here);
    int c, func, indent = 0;
    const char *eos, *ptr, *ptr_end;
    long len;
    rb_parser_string_t *str = 0;
    rb_encoding *enc = p->enc;
    rb_encoding *base_enc = 0;
    int bol;

    eos = PARSER_STRING_PTR(here->lastline) + here->offset;
    len = here->length;
    indent = (func = here->func) & STR_FUNC_INDENT;

    if ((c = nextc(p)) == -1) {
      error:
        if (!has_delayed_token(p)) {
            dispatch_scan_event(p, tSTRING_CONTENT);
        }
        else if (p->delayed.end_line + 1 == p->ruby_sourceline) {
            ptrdiff_t delayed_length = p->lex.pcur - p->lex.ptok;
            if (delayed_length > 0) {
                if (!(func & STR_FUNC_REGEXP)) {
                    int cr = ENC_CODERANGE_UNKNOWN;
                    rb_str_coderange_scan_restartable(p->lex.ptok, p->lex.pcur, enc, &cr);
                    if (cr != ENC_CODERANGE_7BIT &&
                        rb_is_usascii_enc(p->enc) &&
                        enc != rb_utf8_encoding()) {
                        enc = rb_ascii8bit_encoding();
                    }
                }
                rb_parser_enc_str_buf_cat(p, p->delayed.token, p->lex.ptok, delayed_length, enc);
            }
            dispatch_delayed_token(p, tSTRING_CONTENT);
        }
        else {
            dispatch_delayed_token(p, tSTRING_CONTENT);
            dispatch_scan_event(p, tSTRING_CONTENT);
        }
        lex_goto_eol(p);
        heredoc_restore(p, &p->lex.strterm->u.heredoc);
        compile_error(p, "can't find string \"%.*s\" anywhere before EOF",
                      (int)len, eos);
        token_flush(p);
        SET_LEX_STATE(EXPR_END);
        return tSTRING_END;
    }
    bol = was_bol(p);
    if (!bol) {
        /* not beginning of line, cannot be the terminator */
    }
    else if (p->heredoc_line_indent == -1) {
        /* `heredoc_line_indent == -1` means
         * - "after an interpolation in the same line", or
         * - "in a continuing line"
         */
        p->heredoc_line_indent = 0;
    }
    else if (whole_match_p(p, eos, len, indent)) {
        dispatch_heredoc_end(p);
      restore:
        heredoc_restore(p, &p->lex.strterm->u.heredoc);
        token_flush(p);
        SET_LEX_STATE(EXPR_END);
        return tSTRING_END;
    }

    if (!(func & STR_FUNC_EXPAND)) {
        do {
            ptr = PARSER_STRING_PTR(p->lex.lastline);
            ptr_end = p->lex.pend;
            if (ptr_end > ptr) {
                switch (ptr_end[-1]) {
                  case '\n':
                    if (--ptr_end == ptr || ptr_end[-1] != '\r') {
                        ptr_end++;
                        break;
                    }
                  case '\r':
                    --ptr_end;
                }
            }

            if (p->heredoc_indent > 0) {
                long i = 0;
                while (ptr + i < ptr_end && parser_update_heredoc_indent(p, ptr[i]))
                    i++;
                p->heredoc_line_indent = 0;
            }

            if (str)
                parser_str_cat(str, ptr, ptr_end - ptr);
            else
                str = rb_parser_encoding_string_new(p, ptr, ptr_end - ptr, enc);
            if (!lex_eol_ptr_p(p, ptr_end)) parser_str_cat_cstr(str, "\n");
            lex_goto_eol(p);
            if (p->heredoc_indent > 0) {
                goto flush_str;
            }
            if (nextc(p) == -1) {
                if (str) {
                    rb_parser_string_free(p, str);
                    str = 0;
                }
                goto error;
            }
        } while (!whole_match_p(p, eos, len, indent));
    }
    else {
        /*	int mb = ENC_CODERANGE_7BIT, *mbp = &mb;*/
        newtok(p);
        if (c == '#') {
            enum yytokentype t = parser_peek_variable_name(p);
            if (p->heredoc_line_indent != -1) {
                if (p->heredoc_indent > p->heredoc_line_indent) {
                    p->heredoc_indent = p->heredoc_line_indent;
                }
                p->heredoc_line_indent = -1;
            }
            if (t) return t;
            tokadd(p, '#');
            c = nextc(p);
        }
        do {
            pushback(p, c);
            enc = p->enc;
            if ((c = tokadd_string(p, func, '\n', 0, NULL, &enc, &base_enc)) == -1) {
                if (p->eofp) goto error;
                goto restore;
            }
            if (c != '\n') {
                if (c == '\\') p->heredoc_line_indent = -1;
              flush:
                str = STR_NEW3(tok(p), toklen(p), enc, func);
              flush_str:
                set_yylval_str(str);
                flush_string_content(p, enc, 0);
                return tSTRING_CONTENT;
            }
            tokadd(p, nextc(p));
            if (p->heredoc_indent > 0) {
                lex_goto_eol(p);
                goto flush;
            }
            /*	    if (mbp && mb == ENC_CODERANGE_UNKNOWN) mbp = 0;*/
            if ((c = nextc(p)) == -1) goto error;
        } while (!whole_match_p(p, eos, len, indent));
        str = STR_NEW3(tok(p), toklen(p), enc, func);
    }
    dispatch_heredoc_end(p);
    heredoc_restore(p, &p->lex.strterm->u.heredoc);
    token_flush(p);
    p->lex.strterm = NEW_STRTERM(func | STR_FUNC_TERM, 0, 0);
    set_yylval_str(str);

    return tSTRING_CONTENT;
}

#include "lex.c"

static int
arg_ambiguous(struct parser_params *p, char c)
{
#ifndef RIPPER
    rb_warning1("ambiguous first argument; put parentheses or a space even after '%c' operator", WARN_I(c));
#else
    dispatch1(arg_ambiguous, rb_usascii_str_new(&c, 1));
#endif
    return TRUE;
}

/* returns true value if formal argument error;
 * Qtrue, or error message if ripper */
static VALUE
formal_argument_error(struct parser_params *p, ID id)
{
    switch (id_type(id)) {
      case ID_LOCAL:
        break;
# define ERR(mesg) rb_str_new_cstr(mesg)
      case ID_CONST:
        return ERR("formal argument cannot be a constant");
      case ID_INSTANCE:
        return ERR("formal argument cannot be an instance variable");
      case ID_GLOBAL:
        return ERR("formal argument cannot be a global variable");
      case ID_CLASS:
        return ERR("formal argument cannot be a class variable");
      default:
        return ERR("formal argument must be local variable");
#undef ERR
    }
    shadowing_lvar(p, id);

    return Qfalse;
}

static int
lvar_defined(struct parser_params *p, ID id)
{
    return (dyna_in_block(p) && dvar_defined(p, id)) || local_id(p, id);
}

/* emacsen -*- hack */
static long
parser_encode_length(struct parser_params *p, const char *name, long len)
{
    long nlen;

    if (len > 5 && name[nlen = len - 5] == '-') {
        if (rb_memcicmp(name + nlen + 1, "unix", 4) == 0)
            return nlen;
    }
    if (len > 4 && name[nlen = len - 4] == '-') {
        if (rb_memcicmp(name + nlen + 1, "dos", 3) == 0)
            return nlen;
        if (rb_memcicmp(name + nlen + 1, "mac", 3) == 0 &&
            !(len == 8 && rb_memcicmp(name, "utf8-mac", len) == 0))
            /* exclude UTF8-MAC because the encoding named "UTF8" doesn't exist in Ruby */
            return nlen;
    }
    return len;
}

static void
parser_set_encode(struct parser_params *p, const char *name, long len)
{
    rb_encoding *enc;
    VALUE excargs[3];
    int idx = 0;

    const char *wrong = 0;
    switch (*name) {
      case 'e': case 'E': wrong = "external"; break;
      case 'i': case 'I': wrong = "internal"; break;
      case 'f': case 'F': wrong = "filesystem"; break;
      case 'l': case 'L': wrong = "locale"; break;
    }
    if (memchr(name, '\0', len)) goto unknown;
    if (wrong && STRCASECMP(name, wrong) == 0) goto unknown;
    idx = rb_enc_find_index(name);
    if (idx < 0) {
      unknown:
        excargs[1] = rb_sprintf("unknown encoding name: %s", name);
      error:
        excargs[0] = rb_eArgError;
        excargs[2] = rb_make_backtrace();
        rb_ary_unshift(excargs[2], rb_sprintf("%"PRIsVALUE":%d", p->ruby_sourcefile_string, p->ruby_sourceline));
        VALUE exc = rb_make_exception(3, excargs);
        rb_code_location_t location = current_code_location(p);
        ruby_show_error_line(p, exc, &location, p->ruby_sourceline, p->lex.lastline);

        rb_exc_raise(exc);
    }
    enc = rb_enc_from_index(idx);
    if (!rb_enc_asciicompat(enc)) {
        excargs[1] = rb_sprintf("%s is not ASCII compatible", rb_enc_name(enc));
        goto error;
    }
    p->enc = enc;
}

static bool
comment_at_top(struct parser_params *p)
{
    if (p->token_seen) return false;
    return (p->line_count == (p->has_shebang ? 2 : 1));
}

typedef long (*rb_magic_comment_length_t)(struct parser_params *p, const char *name, long len);
typedef void (*rb_magic_comment_setter_t)(struct parser_params *p, const char *name, const char *val, long len);

static int parser_invalid_pragma_value(struct parser_params *p, const char *name, const char *val);

static void
magic_comment_encoding(struct parser_params *p, const char *name, const char *val, long len)
{
    if (!comment_at_top(p)) {
        return;
    }
    parser_set_encode(p, val, len);
}

static int
magic_comment_value_eq(const char *val, long len, const char *str)
{
    return len == (long)strlen(str) && STRNCASECMP(val, str, len) == 0;
}

static int
parser_get_bool(struct parser_params *p, const char *name, const char *val, long len)
{
    switch (*val) {
      case 't': case 'T':
        if (magic_comment_value_eq(val, len, "true")) {
            return TRUE;
        }
        break;
      case 'f': case 'F':
        if (magic_comment_value_eq(val, len, "false")) {
            return FALSE;
        }
        break;
    }
    return parser_invalid_pragma_value(p, name, val);
}

static int
parser_invalid_pragma_value(struct parser_params *p, const char *name, const char *val)
{
    rb_warning2("invalid value for %s: %s", WARN_S(name), WARN_S(val));
    return -1;
}

static void
parser_set_token_info(struct parser_params *p, const char *name, const char *val, long len)
{
    int b = parser_get_bool(p, name, val, len);
    if (b >= 0) p->token_info_enabled = b;
}

static void
parser_set_frozen_string_literal(struct parser_params *p, const char *name, const char *val, long len)
{
    int b;

    if (p->token_seen) {
        rb_warning1("'%s' is ignored after any tokens", WARN_S(name));
        return;
    }

    b = parser_get_bool(p, name, val, len);
    if (b < 0) return;

    p->frozen_string_literal = b;
}

static void
parser_set_shareable_constant_value(struct parser_params *p, const char *name, const char *val, long len)
{
    for (const char *s = p->lex.pbeg, *e = p->lex.pcur; s < e; ++s) {
        if (*s == ' ' || *s == '\t') continue;
        if (*s == '#') break;
        rb_warning1("'%s' is ignored unless in comment-only line", WARN_S(name));
        return;
    }

    switch (*val) {
      case 'n': case 'N':
        if (magic_comment_value_eq(val, len, "none")) {
            p->ctxt.shareable_constant_value = rb_parser_shareable_none;
            return;
        }
        break;
      case 'l': case 'L':
        if (magic_comment_value_eq(val, len, "literal")) {
            p->ctxt.shareable_constant_value = rb_parser_shareable_literal;
            return;
        }
        break;
      case 'e': case 'E':
        if (magic_comment_value_eq(val, len, "experimental_copy")) {
            p->ctxt.shareable_constant_value = rb_parser_shareable_copy;
            return;
        }
        if (magic_comment_value_eq(val, len, "experimental_everything")) {
            p->ctxt.shareable_constant_value = rb_parser_shareable_everything;
            return;
        }
        break;
    }
    parser_invalid_pragma_value(p, name, val);
}

# if WARN_PAST_SCOPE
static void
parser_set_past_scope(struct parser_params *p, const char *name, const char *val, long len)
{
    int b = parser_get_bool(p, name, val, len);
    if (b >= 0) p->past_scope_enabled = b;
}
# endif

struct magic_comment {
    const char *name;
    rb_magic_comment_setter_t func;
    rb_magic_comment_length_t length;
};

static const struct magic_comment magic_comments[] = {
    {"coding", magic_comment_encoding, parser_encode_length},
    {"encoding", magic_comment_encoding, parser_encode_length},
    {"frozen_string_literal", parser_set_frozen_string_literal},
    {"shareable_constant_value", parser_set_shareable_constant_value},
    {"warn_indent", parser_set_token_info},
# if WARN_PAST_SCOPE
    {"warn_past_scope", parser_set_past_scope},
# endif
};

static const char *
magic_comment_marker(const char *str, long len)
{
    long i = 2;

    while (i < len) {
        switch (str[i]) {
          case '-':
            if (str[i-1] == '*' && str[i-2] == '-') {
                return str + i + 1;
            }
            i += 2;
            break;
          case '*':
            if (i + 1 >= len) return 0;
            if (str[i+1] != '-') {
                i += 4;
            }
            else if (str[i-1] != '-') {
                i += 2;
            }
            else {
                return str + i + 2;
            }
            break;
          default:
            i += 3;
            break;
        }
    }
    return 0;
}

static int
parser_magic_comment(struct parser_params *p, const char *str, long len)
{
    int indicator = 0;
    VALUE name = 0, val = 0;
    const char *beg, *end, *vbeg, *vend;
#define str_copy(_s, _p, _n) ((_s) \
        ? (void)(rb_str_resize((_s), (_n)), \
           MEMCPY(RSTRING_PTR(_s), (_p), char, (_n)), (_s)) \
        : (void)((_s) = STR_NEW((_p), (_n))))

    if (len <= 7) return FALSE;
    if (!!(beg = magic_comment_marker(str, len))) {
        if (!(end = magic_comment_marker(beg, str + len - beg)))
            return FALSE;
        indicator = TRUE;
        str = beg;
        len = end - beg - 3;
    }

    /* %r"([^\\s\'\":;]+)\\s*:\\s*(\"(?:\\\\.|[^\"])*\"|[^\"\\s;]+)[\\s;]*" */
    while (len > 0) {
        const struct magic_comment *mc = magic_comments;
        char *s;
        int i;
        long n = 0;

        for (; len > 0 && *str; str++, --len) {
            switch (*str) {
              case '\'': case '"': case ':': case ';':
                continue;
            }
            if (!ISSPACE(*str)) break;
        }
        for (beg = str; len > 0; str++, --len) {
            switch (*str) {
              case '\'': case '"': case ':': case ';':
                break;
              default:
                if (ISSPACE(*str)) break;
                continue;
            }
            break;
        }
        for (end = str; len > 0 && ISSPACE(*str); str++, --len);
        if (!len) break;
        if (*str != ':') {
            if (!indicator) return FALSE;
            continue;
        }

        do str++; while (--len > 0 && ISSPACE(*str));
        if (!len) break;
        const char *tok_beg = str;
        if (*str == '"') {
            for (vbeg = ++str; --len > 0 && *str != '"'; str++) {
                if (*str == '\\') {
                    --len;
                    ++str;
                }
            }
            vend = str;
            if (len) {
                --len;
                ++str;
            }
        }
        else {
            for (vbeg = str; len > 0 && *str != '"' && *str != ';' && !ISSPACE(*str); --len, str++);
            vend = str;
        }
        const char *tok_end = str;
        if (indicator) {
            while (len > 0 && (*str == ';' || ISSPACE(*str))) --len, str++;
        }
        else {
            while (len > 0 && (ISSPACE(*str))) --len, str++;
            if (len) return FALSE;
        }

        n = end - beg;
        str_copy(name, beg, n);
        s = RSTRING_PTR(name);
        for (i = 0; i < n; ++i) {
            if (s[i] == '-') s[i] = '_';
        }
        if (!memchr(s, '\0', n)) {
            do {
                if (STRNCASECMP(mc->name, s, n) == 0 && !mc->name[n]) {
                    n = vend - vbeg;
                    if (mc->length) {
                        n = (*mc->length)(p, vbeg, n);
                    }
                    str_copy(val, vbeg, n);
                    p->lex.ptok = tok_beg;
                    p->lex.pcur = tok_end;
                    (*mc->func)(p, mc->name, RSTRING_PTR(val), RSTRING_LEN(val));
                    break;
                }
            } while (++mc < magic_comments + numberof(magic_comments));
        }
#ifdef RIPPER
        str_copy(val, vbeg, vend - vbeg);
        dispatch2(magic_comment, name, val);
#endif
    }

    return TRUE;
}

static void
set_file_encoding(struct parser_params *p, const char *str, const char *send)
{
    int sep = 0;
    const char *beg = str;
    VALUE s;

    for (;;) {
        if (send - str <= 6) return;
        switch (str[6]) {
          case 'C': case 'c': str += 6; continue;
          case 'O': case 'o': str += 5; continue;
          case 'D': case 'd': str += 4; continue;
          case 'I': case 'i': str += 3; continue;
          case 'N': case 'n': str += 2; continue;
          case 'G': case 'g': str += 1; continue;
          case '=': case ':':
            sep = 1;
            str += 6;
            break;
          default:
            str += 6;
            if (ISSPACE(*str)) break;
            continue;
        }
        if (STRNCASECMP(str-6, "coding", 6) == 0) break;
        sep = 0;
    }
    for (;;) {
        do {
            if (++str >= send) return;
        } while (ISSPACE(*str));
        if (sep) break;
        if (*str != '=' && *str != ':') return;
        sep = 1;
        str++;
    }
    beg = str;
    while ((*str == '-' || *str == '_' || ISALNUM(*str)) && ++str < send);
    s = rb_str_new(beg, parser_encode_length(p, beg, str - beg));
    p->lex.ptok = beg;
    p->lex.pcur = str;
    parser_set_encode(p, RSTRING_PTR(s), RSTRING_LEN(s));
    rb_str_resize(s, 0);
}

static void
parser_prepare(struct parser_params *p)
{
    int c = nextc0(p, FALSE);
    p->token_info_enabled = !compile_for_eval && RTEST(ruby_verbose);
    switch (c) {
      case '#':
        if (peek(p, '!')) p->has_shebang = 1;
        break;
      case 0xef:		/* UTF-8 BOM marker */
        if (!lex_eol_n_p(p, 1) &&
            (unsigned char)p->lex.pcur[0] == 0xbb &&
            (unsigned char)p->lex.pcur[1] == 0xbf) {
            p->enc = rb_utf8_encoding();
            p->lex.pcur += 2;
            p->lex.line_offset += 3;
            p->lex.pbeg = p->lex.pcur;
            token_flush(p);
            return;
        }
        break;
      case -1:   /* end of script. */
        return;
    }
    pushback(p, c);
    p->enc = rb_parser_str_get_encoding(p->lex.lastline);
}

#ifndef RIPPER
#define ambiguous_operator(tok, op, syn) ( \
    rb_warning0("'"op"' after local variable or literal is interpreted as binary operator"), \
    rb_warning0("even though it seems like "syn""))
#else
#define ambiguous_operator(tok, op, syn) \
    dispatch2(operator_ambiguous, TOKEN2VAL(tok), rb_str_new_cstr(syn))
#endif
#define warn_balanced(tok, op, syn) ((void) \
    (!IS_lex_state_for(last_state, EXPR_CLASS|EXPR_DOT|EXPR_FNAME|EXPR_ENDFN) && \
     space_seen && !ISSPACE(c) && \
     (ambiguous_operator(tok, op, syn), 0)), \
     (enum yytokentype)(tok))

static enum yytokentype
no_digits(struct parser_params *p)
{
    yyerror0("numeric literal without digits");
    if (peek(p, '_')) nextc(p);
    /* dummy 0, for tUMINUS_NUM at numeric */
    return set_number_literal(p, tINTEGER, 0, 10, 0);
}

static enum yytokentype
parse_numeric(struct parser_params *p, int c)
{
    int is_float, seen_point, seen_e, nondigit;
    int suffix;

    is_float = seen_point = seen_e = nondigit = 0;
    SET_LEX_STATE(EXPR_END);
    newtok(p);
    if (c == '-' || c == '+') {
        tokadd(p, c);
        c = nextc(p);
    }
    if (c == '0') {
        int start = toklen(p);
        c = nextc(p);
        if (c == 'x' || c == 'X') {
            /* hexadecimal */
            c = nextc(p);
            if (c != -1 && ISXDIGIT(c)) {
                do {
                    if (c == '_') {
                        if (nondigit) break;
                        nondigit = c;
                        continue;
                    }
                    if (!ISXDIGIT(c)) break;
                    nondigit = 0;
                    tokadd(p, c);
                } while ((c = nextc(p)) != -1);
            }
            pushback(p, c);
            tokfix(p);
            if (toklen(p) == start) {
                return no_digits(p);
            }
            else if (nondigit) goto trailing_uc;
            suffix = number_literal_suffix(p, NUM_SUFFIX_ALL);
            return set_number_literal(p, tINTEGER, suffix, 16, 0);
        }
        if (c == 'b' || c == 'B') {
            /* binary */
            c = nextc(p);
            if (c == '0' || c == '1') {
                do {
                    if (c == '_') {
                        if (nondigit) break;
                        nondigit = c;
                        continue;
                    }
                    if (c != '0' && c != '1') break;
                    nondigit = 0;
                    tokadd(p, c);
                } while ((c = nextc(p)) != -1);
            }
            pushback(p, c);
            tokfix(p);
            if (toklen(p) == start) {
                return no_digits(p);
            }
            else if (nondigit) goto trailing_uc;
            suffix = number_literal_suffix(p, NUM_SUFFIX_ALL);
            return set_number_literal(p, tINTEGER, suffix, 2, 0);
        }
        if (c == 'd' || c == 'D') {
            /* decimal */
            c = nextc(p);
            if (c != -1 && ISDIGIT(c)) {
                do {
                    if (c == '_') {
                        if (nondigit) break;
                        nondigit = c;
                        continue;
                    }
                    if (!ISDIGIT(c)) break;
                    nondigit = 0;
                    tokadd(p, c);
                } while ((c = nextc(p)) != -1);
            }
            pushback(p, c);
            tokfix(p);
            if (toklen(p) == start) {
                return no_digits(p);
            }
            else if (nondigit) goto trailing_uc;
            suffix = number_literal_suffix(p, NUM_SUFFIX_ALL);
            return set_number_literal(p, tINTEGER, suffix, 10, 0);
        }
        if (c == '_') {
            /* 0_0 */
            goto octal_number;
        }
        if (c == 'o' || c == 'O') {
            /* prefixed octal */
            c = nextc(p);
            if (c == -1 || c == '_' || !ISDIGIT(c)) {
                tokfix(p);
                return no_digits(p);
            }
        }
        if (c >= '0' && c <= '7') {
            /* octal */
          octal_number:
            do {
                if (c == '_') {
                    if (nondigit) break;
                    nondigit = c;
                    continue;
                }
                if (c < '0' || c > '9') break;
                if (c > '7') goto invalid_octal;
                nondigit = 0;
                tokadd(p, c);
            } while ((c = nextc(p)) != -1);
            if (toklen(p) > start) {
                pushback(p, c);
                tokfix(p);
                if (nondigit) goto trailing_uc;
                suffix = number_literal_suffix(p, NUM_SUFFIX_ALL);
                return set_number_literal(p, tINTEGER, suffix, 8, 0);
            }
            if (nondigit) {
                pushback(p, c);
                goto trailing_uc;
            }
        }
        if (c > '7' && c <= '9') {
          invalid_octal:
            yyerror0("Invalid octal digit");
        }
        else if (c == '.' || c == 'e' || c == 'E') {
            tokadd(p, '0');
        }
        else {
            pushback(p, c);
            tokfix(p);
            suffix = number_literal_suffix(p, NUM_SUFFIX_ALL);
            return set_number_literal(p, tINTEGER, suffix, 10, 0);
        }
    }

    for (;;) {
        switch (c) {
          case '0': case '1': case '2': case '3': case '4':
          case '5': case '6': case '7': case '8': case '9':
            nondigit = 0;
            tokadd(p, c);
            break;

          case '.':
            if (nondigit) goto trailing_uc;
            if (seen_point || seen_e) {
                goto decode_num;
            }
            else {
                int c0 = nextc(p);
                if (c0 == -1 || !ISDIGIT(c0)) {
                    pushback(p, c0);
                    goto decode_num;
                }
                c = c0;
            }
            seen_point = toklen(p);
            tokadd(p, '.');
            tokadd(p, c);
            is_float++;
            nondigit = 0;
            break;

          case 'e':
          case 'E':
            if (nondigit) {
                pushback(p, c);
                c = nondigit;
                goto decode_num;
            }
            if (seen_e) {
                goto decode_num;
            }
            nondigit = c;
            c = nextc(p);
            if (c != '-' && c != '+' && !ISDIGIT(c)) {
                pushback(p, c);
                c = nondigit;
                nondigit = 0;
                goto decode_num;
            }
            tokadd(p, nondigit);
            seen_e++;
            is_float++;
            tokadd(p, c);
            nondigit = (c == '-' || c == '+') ? c : 0;
            break;

          case '_':	/* `_' in number just ignored */
            if (nondigit) goto decode_num;
            nondigit = c;
            break;

          default:
            goto decode_num;
        }
        c = nextc(p);
    }

  decode_num:
    pushback(p, c);
    if (nondigit) {
      trailing_uc:
        literal_flush(p, p->lex.pcur - 1);
        YYLTYPE loc = RUBY_INIT_YYLLOC();
        compile_error(p, "trailing '%c' in number", nondigit);
        parser_show_error_line(p, &loc);
    }
    tokfix(p);
    if (is_float) {
        enum yytokentype type = tFLOAT;

        suffix = number_literal_suffix(p, seen_e ? NUM_SUFFIX_I : NUM_SUFFIX_ALL);
        if (suffix & NUM_SUFFIX_R) {
            type = tRATIONAL;
        }
        else {
            errno = 0;
            strtod(tok(p), 0);
            if (errno == ERANGE) {
                rb_warning1("Float %s out of range", WARN_S(tok(p)));
                errno = 0;
            }
        }
        return set_number_literal(p, type, suffix, 0, seen_point);
    }
    suffix = number_literal_suffix(p, NUM_SUFFIX_ALL);
    return set_number_literal(p, tINTEGER, suffix, 10, 0);
}

static enum yytokentype
parse_qmark(struct parser_params *p, int space_seen)
{
    rb_encoding *enc;
    register int c;
    rb_parser_string_t *lit;
    const char *start = p->lex.pcur;

    if (IS_END()) {
        SET_LEX_STATE(EXPR_VALUE);
        return '?';
    }
    c = nextc(p);
    if (c == -1) {
        compile_error(p, "incomplete character syntax");
        return 0;
    }
    if (rb_enc_isspace(c, p->enc)) {
        if (!IS_ARG()) {
            int c2 = escaped_control_code(c);
            if (c2) {
                WARN_SPACE_CHAR(c2, "?");
            }
        }
      ternary:
        pushback(p, c);
        SET_LEX_STATE(EXPR_VALUE);
        return '?';
    }
    newtok(p);
    enc = p->enc;
    int w = parser_precise_mbclen(p, start);
    if (is_identchar(p, start, p->lex.pend, p->enc) &&
        !(lex_eol_ptr_n_p(p, start, w) || !is_identchar(p, start + w, p->lex.pend, p->enc))) {
        if (space_seen) {
            const char *ptr = start;
            do {
                int n = parser_precise_mbclen(p, ptr);
                if (n < 0) return -1;
                ptr += n;
            } while (!lex_eol_ptr_p(p, ptr) && is_identchar(p, ptr, p->lex.pend, p->enc));
            rb_warn2("'?' just followed by '%.*s' is interpreted as" \
                     " a conditional operator, put a space after '?'",
                     WARN_I((int)(ptr - start)), WARN_S_L(start, (ptr - start)));
        }
        goto ternary;
    }
    else if (c == '\\') {
        if (peek(p, 'u')) {
            nextc(p);
            enc = rb_utf8_encoding();
            tokadd_utf8(p, &enc, -1, 0, 0);
        }
        else if (!ISASCII(c = peekc(p)) && c != -1) {
            nextc(p);
            if (tokadd_mbchar(p, c) == -1) return 0;
        }
        else {
            c = read_escape(p, 0, p->lex.pcur - rb_strlen_lit("?\\"));
            tokadd(p, c);
        }
    }
    else {
        if (tokadd_mbchar(p, c) == -1) return 0;
    }
    tokfix(p);
    lit = STR_NEW3(tok(p), toklen(p), enc, 0);
    set_yylval_str(lit);
    SET_LEX_STATE(EXPR_END);
    return tCHAR;
}

static enum yytokentype
parse_percent(struct parser_params *p, const int space_seen, const enum lex_state_e last_state)
{
    register int c;
    const char *ptok = p->lex.pcur;

    if (IS_BEG()) {
        int term;
        int paren;

        c = nextc(p);
      quotation:
        if (c == -1) goto unterminated;
        if (!ISALNUM(c)) {
            term = c;
            if (!ISASCII(c)) goto unknown;
            c = 'Q';
        }
        else {
            term = nextc(p);
            if (rb_enc_isalnum(term, p->enc) || !parser_isascii(p)) {
              unknown:
                pushback(p, term);
                c = parser_precise_mbclen(p, p->lex.pcur);
                if (c < 0) return 0;
                p->lex.pcur += c;
                yyerror0("unknown type of %string");
                return 0;
            }
        }
        if (term == -1) {
          unterminated:
            compile_error(p, "unterminated quoted string meets end of file");
            return 0;
        }
        paren = term;
        if (term == '(') term = ')';
        else if (term == '[') term = ']';
        else if (term == '{') term = '}';
        else if (term == '<') term = '>';
        else paren = 0;

        p->lex.ptok = ptok-1;
        switch (c) {
          case 'Q':
            p->lex.strterm = NEW_STRTERM(str_dquote, term, paren);
            return tSTRING_BEG;

          case 'q':
            p->lex.strterm = NEW_STRTERM(str_squote, term, paren);
            return tSTRING_BEG;

          case 'W':
            p->lex.strterm = NEW_STRTERM(str_dword, term, paren);
            return tWORDS_BEG;

          case 'w':
            p->lex.strterm = NEW_STRTERM(str_sword, term, paren);
            return tQWORDS_BEG;

          case 'I':
            p->lex.strterm = NEW_STRTERM(str_dword, term, paren);
            return tSYMBOLS_BEG;

          case 'i':
            p->lex.strterm = NEW_STRTERM(str_sword, term, paren);
            return tQSYMBOLS_BEG;

          case 'x':
            p->lex.strterm = NEW_STRTERM(str_xquote, term, paren);
            return tXSTRING_BEG;

          case 'r':
            p->lex.strterm = NEW_STRTERM(str_regexp, term, paren);
            return tREGEXP_BEG;

          case 's':
            p->lex.strterm = NEW_STRTERM(str_ssym, term, paren);
            SET_LEX_STATE(EXPR_FNAME|EXPR_FITEM);
            return tSYMBEG;

          default:
            yyerror0("unknown type of %string");
            return 0;
        }
    }
    if ((c = nextc(p)) == '=') {
        set_yylval_id('%');
        SET_LEX_STATE(EXPR_BEG);
        return tOP_ASGN;
    }
    if (IS_SPCARG(c) || (IS_lex_state(EXPR_FITEM) && c == 's')) {
        goto quotation;
    }
    SET_LEX_STATE(IS_AFTER_OPERATOR() ? EXPR_ARG : EXPR_BEG);
    pushback(p, c);
    return warn_balanced('%', "%%", "string literal");
}

static int
tokadd_ident(struct parser_params *p, int c)
{
    do {
        if (tokadd_mbchar(p, c) == -1) return -1;
        c = nextc(p);
    } while (parser_is_identchar(p));
    pushback(p, c);
    return 0;
}

static ID
tokenize_ident(struct parser_params *p)
{
    ID ident = TOK_INTERN();

    set_yylval_name(ident);

    return ident;
}

static int
parse_numvar(struct parser_params *p)
{
    size_t len;
    int overflow;
    unsigned long n = ruby_scan_digits(tok(p)+1, toklen(p)-1, 10, &len, &overflow);
    const unsigned long nth_ref_max =
        ((FIXNUM_MAX < INT_MAX) ? FIXNUM_MAX : INT_MAX) >> 1;
    /* NTH_REF is left-shifted to be ORed with back-ref flag and
     * turned into a Fixnum, in compile.c */

    if (overflow || n > nth_ref_max) {
        /* compile_error()? */
        rb_warn1("'%s' is too big for a number variable, always nil", WARN_S(tok(p)));
        return 0;		/* $0 is $PROGRAM_NAME, not NTH_REF */
    }
    else {
        return (int)n;
    }
}

static enum yytokentype
parse_gvar(struct parser_params *p, const enum lex_state_e last_state)
{
    const char *ptr = p->lex.pcur;
    register int c;

    SET_LEX_STATE(EXPR_END);
    p->lex.ptok = ptr - 1; /* from '$' */
    newtok(p);
    c = nextc(p);
    switch (c) {
      case '_':		/* $_: last read line string */
        c = nextc(p);
        if (parser_is_identchar(p)) {
            tokadd(p, '$');
            tokadd(p, '_');
            break;
        }
        pushback(p, c);
        c = '_';
        /* fall through */
      case '~': 	/* $~: match-data */
      case '*': 	/* $*: argv */
      case '$': 	/* $$: pid */
      case '?': 	/* $?: last status */
      case '!': 	/* $!: error string */
      case '@': 	/* $@: error position */
      case '/': 	/* $/: input record separator */
      case '\\':	/* $\: output record separator */
      case ';': 	/* $;: field separator */
      case ',': 	/* $,: output field separator */
      case '.': 	/* $.: last read line number */
      case '=': 	/* $=: ignorecase */
      case ':': 	/* $:: load path */
      case '<': 	/* $<: default input handle */
      case '>': 	/* $>: default output handle */
      case '\"':	/* $": already loaded files */
        tokadd(p, '$');
        tokadd(p, c);
        goto gvar;

      case '-':
        tokadd(p, '$');
        tokadd(p, c);
        c = nextc(p);
        if (parser_is_identchar(p)) {
            if (tokadd_mbchar(p, c) == -1) return 0;
        }
        else {
            pushback(p, c);
            pushback(p, '-');
            return '$';
        }
      gvar:
        tokenize_ident(p);
        return tGVAR;

      case '&': 	/* $&: last match */
      case '`': 	/* $`: string before last match */
      case '\'':	/* $': string after last match */
      case '+': 	/* $+: string matches last paren. */
        if (IS_lex_state_for(last_state, EXPR_FNAME)) {
            tokadd(p, '$');
            tokadd(p, c);
            goto gvar;
        }
        return tBACK_REF;

      case '1': case '2': case '3':
      case '4': case '5': case '6':
      case '7': case '8': case '9':
        tokadd(p, '$');
        do {
            tokadd(p, c);
            c = nextc(p);
        } while (c != -1 && ISDIGIT(c));
        pushback(p, c);
        if (IS_lex_state_for(last_state, EXPR_FNAME)) goto gvar;
        tokfix(p);
        c = parse_numvar(p);
        return tNTH_REF;

      default:
        if (!parser_is_identchar(p)) {
            YYLTYPE loc = RUBY_INIT_YYLLOC();
            if (c == -1 || ISSPACE(c)) {
                compile_error(p, "'$' without identifiers is not allowed as a global variable name");
            }
            else {
#ifdef RIPPER
                pushback(p, c);
#endif
                compile_error(p, "'$%c' is not allowed as a global variable name", c);
            }
            parser_show_error_line(p, &loc);
            set_yylval_noname();
            return tGVAR;
        }
        /* fall through */
      case '0':
        tokadd(p, '$');
    }

    if (tokadd_ident(p, c)) return 0;
    SET_LEX_STATE(EXPR_END);
    if (VALID_SYMNAME_P(tok(p), toklen(p), p->enc, ID_GLOBAL)) {
        tokenize_ident(p);
    }
    else {
        compile_error(p, "'%.*s' is not allowed as a global variable name", toklen(p), tok(p));
        set_yylval_noname();
    }
    return tGVAR;
}

static enum yytokentype
parse_atmark(struct parser_params *p, const enum lex_state_e last_state)
{
    const char *ptr = p->lex.pcur;
    enum yytokentype result = tIVAR;
    register int c = nextc(p);
    YYLTYPE loc;

    p->lex.ptok = ptr - 1; /* from '@' */
    newtok(p);
    tokadd(p, '@');
    if (c == '@') {
        result = tCVAR;
        tokadd(p, '@');
        c = nextc(p);
    }
    SET_LEX_STATE(IS_lex_state_for(last_state, EXPR_FNAME) ? EXPR_ENDFN : EXPR_END);
    if (c == -1 || !parser_is_identchar(p)) {
        pushback(p, c);
        RUBY_SET_YYLLOC(loc);
        if (result == tIVAR) {
            compile_error(p, "'@' without identifiers is not allowed as an instance variable name");
        }
        else {
            compile_error(p, "'@@' without identifiers is not allowed as a class variable name");
        }
        parser_show_error_line(p, &loc);
        set_yylval_noname();
        SET_LEX_STATE(EXPR_END);
        return result;
    }
    else if (ISDIGIT(c)) {
        pushback(p, c);
        RUBY_SET_YYLLOC(loc);
        if (result == tIVAR) {
            compile_error(p, "'@%c' is not allowed as an instance variable name", c);
        }
        else {
            compile_error(p, "'@@%c' is not allowed as a class variable name", c);
        }
        parser_show_error_line(p, &loc);
        set_yylval_noname();
        SET_LEX_STATE(EXPR_END);
        return result;
    }

    if (tokadd_ident(p, c)) return 0;
    tokenize_ident(p);
    return result;
}

static enum yytokentype
parse_ident(struct parser_params *p, int c, int cmd_state)
{
    enum yytokentype result;
    bool is_ascii = true;
    const enum lex_state_e last_state = p->lex.state;
    ID ident;
    int enforce_keyword_end = 0;

    do {
        if (!ISASCII(c)) is_ascii = false;
        if (tokadd_mbchar(p, c) == -1) return 0;
        c = nextc(p);
    } while (parser_is_identchar(p));
    if ((c == '!' || c == '?') && !peek(p, '=')) {
        result = tFID;
        tokadd(p, c);
    }
    else if (c == '=' && IS_lex_state(EXPR_FNAME) &&
             (!peek(p, '~') && !peek(p, '>') && (!peek(p, '=') || (peek_n(p, '>', 1))))) {
        result = tIDENTIFIER;
        tokadd(p, c);
    }
    else {
        result = tCONSTANT;	/* assume provisionally */
        pushback(p, c);
    }
    tokfix(p);

    if (IS_LABEL_POSSIBLE()) {
        if (IS_LABEL_SUFFIX(0)) {
            SET_LEX_STATE(EXPR_ARG|EXPR_LABELED);
            nextc(p);
            tokenize_ident(p);
            return tLABEL;
        }
    }

    if (is_ascii && (!IS_lex_state(EXPR_DOT) || enforce_keyword_end)) {
        const struct kwtable *kw;

        /* See if it is a reserved word.  */
        kw = rb_reserved_word(tok(p), toklen(p));
        if (kw) {
            enum lex_state_e state = p->lex.state;
            if (IS_lex_state_for(state, EXPR_FNAME)) {
                SET_LEX_STATE(EXPR_ENDFN);
                set_yylval_name(rb_intern2(tok(p), toklen(p)));
                return kw->id[0];
            }
            SET_LEX_STATE(kw->state);
            if (IS_lex_state(EXPR_BEG)) {
                p->command_start = TRUE;
            }
            if (kw->id[0] == keyword_do) {
                if (lambda_beginning_p()) {
                    p->lex.lpar_beg = -1; /* make lambda_beginning_p() == FALSE in the body of "-> do ... end" */
                    return keyword_do_LAMBDA;
                }
                if (COND_P()) return keyword_do_cond;
                if (CMDARG_P() && !IS_lex_state_for(state, EXPR_CMDARG))
                    return keyword_do_block;
                return keyword_do;
            }
            if (IS_lex_state_for(state, (EXPR_BEG | EXPR_LABELED | EXPR_CLASS)))
                return kw->id[0];
            else {
                if (kw->id[0] != kw->id[1])
                    SET_LEX_STATE(EXPR_BEG | EXPR_LABEL);
                return kw->id[1];
            }
        }
    }

    if (IS_lex_state(EXPR_BEG_ANY | EXPR_ARG_ANY | EXPR_DOT)) {
        if (cmd_state) {
            SET_LEX_STATE(EXPR_CMDARG);
        }
        else {
            SET_LEX_STATE(EXPR_ARG);
        }
    }
    else if (p->lex.state == EXPR_FNAME) {
        SET_LEX_STATE(EXPR_ENDFN);
    }
    else {
        SET_LEX_STATE(EXPR_END);
    }

    ident = tokenize_ident(p);
    if (result == tCONSTANT && is_local_id(ident)) result = tIDENTIFIER;
    if (!IS_lex_state_for(last_state, EXPR_DOT|EXPR_FNAME) &&
        (result == tIDENTIFIER) && /* not EXPR_FNAME, not attrasgn */
        (lvar_defined(p, ident) || NUMPARAM_ID_P(ident))) {
        SET_LEX_STATE(EXPR_END|EXPR_LABEL);
    }
    return result;
}

static void
warn_cr(struct parser_params *p)
{
    if (!p->cr_seen) {
        p->cr_seen = TRUE;
        /* carried over with p->lex.nextline for nextc() */
        rb_warn0("encountered \\r in middle of line, treated as a mere space");
    }
}

static enum yytokentype
parser_yylex(struct parser_params *p)
{
    register int c;
    int space_seen = 0;
    int cmd_state;
    int label;
    enum lex_state_e last_state;
    int fallthru = FALSE;
    int token_seen = p->token_seen;

    if (p->lex.strterm) {
        if (strterm_is_heredoc(p->lex.strterm)) {
            token_flush(p);
            return here_document(p, &p->lex.strterm->u.heredoc);
        }
        else {
            token_flush(p);
            return parse_string(p, &p->lex.strterm->u.literal);
        }
    }
    cmd_state = p->command_start;
    p->command_start = FALSE;
    p->token_seen = TRUE;
  retry:
    last_state = p->lex.state;
    switch (c = nextc(p)) {
      case '\0':		/* NUL */
      case '\004':		/* ^D */
      case '\032':		/* ^Z */
      case -1:			/* end of script. */
        p->eofp = 1;
        /* Set location for end-of-input because dispatch_scan_event is not called. */
        token_flush(p);
        RUBY_SET_YYLLOC(*p->yylloc);
        return END_OF_INPUT;

        /* white spaces */
      case '\r':
        warn_cr(p);
        /* fall through */
      case ' ': case '\t': case '\f':
      case '\13': /* '\v' */
        space_seen = 1;
        while ((c = nextc(p))) {
            switch (c) {
              case '\r':
                warn_cr(p);
                /* fall through */
              case ' ': case '\t': case '\f':
              case '\13': /* '\v' */
                break;
              default:
                goto outofloop;
            }
        }
      outofloop:
        pushback(p, c);
        dispatch_scan_event(p, tSP);
        goto retry;

      case '#':		/* it's a comment */
        p->token_seen = token_seen;
        const char *const pcur = p->lex.pcur, *const ptok = p->lex.ptok;
        /* no magic_comment in shebang line */
        if (!parser_magic_comment(p, p->lex.pcur, p->lex.pend - p->lex.pcur)) {
            if (comment_at_top(p)) {
                set_file_encoding(p, p->lex.pcur, p->lex.pend);
            }
        }
        p->lex.pcur = pcur, p->lex.ptok = ptok;
        lex_goto_eol(p);
        dispatch_scan_event(p, tCOMMENT);
        fallthru = TRUE;
        /* fall through */
      case '\n':
        p->token_seen = token_seen;
        rb_parser_string_t *prevline = p->lex.lastline;
        uint32_t prev_offset = p->lex.line_offset - (uint32_t)(p->lex.pbeg - PARSER_STRING_PTR(prevline));
        c = (IS_lex_state(EXPR_BEG|EXPR_CLASS|EXPR_FNAME|EXPR_DOT) &&
             !IS_lex_state(EXPR_LABELED));
        if (c || IS_lex_state_all(EXPR_ARG|EXPR_LABELED)) {
            if (!fallthru) {
                dispatch_scan_event(p, tIGNORED_NL);
            }
            fallthru = FALSE;
            if (!c && p->ctxt.in_kwarg) {
                goto normal_newline;
            }
            goto retry;
        }
        while (1) {
            switch (c = nextc(p)) {
              case ' ': case '\t': case '\f': case '\r':
              case '\13': /* '\v' */
                space_seen = 1;
                break;
              case '#':
                pushback(p, c);
                if (space_seen) {
                    dispatch_scan_event(p, tSP);
                    token_flush(p);
                }
                goto retry;
              case 'a':
                if (peek_word_at(p, "nd", 2, 0)) goto leading_logical;
                goto bol;
              case 'o':
                if (peek_word_at(p, "r", 1, 0)) goto leading_logical;
                goto bol;
              case '|':
                if (peek(p, '|') && !peek_n(p, '=', 1)) goto leading_logical;
                goto bol;
              case '&':
                if (peek(p, '&') && !peek_n(p, '=', 1)) {
                  leading_logical:
                    pushback(p, c);
                    dispatch_delayed_token(p, tIGNORED_NL);
                    cmd_state = FALSE;
                    goto retry;
                }
                /* fall through */
              case '.': {
                dispatch_delayed_token(p, tIGNORED_NL);
                if (peek(p, '.') == (c == '&')) {
                    pushback(p, c);
                    dispatch_scan_event(p, tSP);
                    goto retry;
                }
              }
              bol:
              default:
                p->ruby_sourceline--;
                p->lex.nextline = p->lex.lastline;
                p->lex.next_line_offset = p->lex.line_offset;
                set_lastline(p, prevline, prev_offset);
              case -1:		/* EOF no decrement*/
                if (c == -1 && space_seen) {
                    dispatch_scan_event(p, tSP);
                }
                lex_goto_eol(p);
                if (c != -1) {
                    token_flush(p);
                    RUBY_SET_YYLLOC(*p->yylloc);
                }
                goto normal_newline;
            }
        }
      normal_newline:
        p->command_start = TRUE;
        SET_LEX_STATE(EXPR_BEG);
        return '\n';

      case '*':
        if ((c = nextc(p)) == '*') {
            if ((c = nextc(p)) == '=') {
                set_yylval_id(idPow);
                SET_LEX_STATE(EXPR_BEG);
                return tOP_ASGN;
            }
            pushback(p, c);
            if (IS_SPCARG(c)) {
                rb_warning0("'**' interpreted as argument prefix");
                c = tDSTAR;
            }
            else if (IS_BEG()) {
                c = tDSTAR;
            }
            else {
                c = warn_balanced((enum ruby_method_ids)tPOW, "**", "argument prefix");
            }
        }
        else {
            if (c == '=') {
                set_yylval_id('*');
                SET_LEX_STATE(EXPR_BEG);
                return tOP_ASGN;
            }
            pushback(p, c);
            if (IS_SPCARG(c)) {
                rb_warning0("'*' interpreted as argument prefix");
                c = tSTAR;
            }
            else if (IS_BEG()) {
                c = tSTAR;
            }
            else {
                c = warn_balanced('*', "*", "argument prefix");
            }
        }
        SET_LEX_STATE(IS_AFTER_OPERATOR() ? EXPR_ARG : EXPR_BEG);
        return c;

      case '!':
        c = nextc(p);
        if (IS_AFTER_OPERATOR()) {
            SET_LEX_STATE(EXPR_ARG);
            if (c == '@') {
                return '!';
            }
        }
        else {
            SET_LEX_STATE(EXPR_BEG);
        }
        if (c == '=') {
            return tNEQ;
        }
        if (c == '~') {
            return tNMATCH;
        }
        pushback(p, c);
        return '!';

      case '=':
        if (was_bol(p)) {
            /* skip embedded rd document */
            if (word_match_p(p, "begin", 5)) {
                int first_p = TRUE;

                lex_goto_eol(p);
                dispatch_scan_event(p, tEMBDOC_BEG);
                for (;;) {
                    lex_goto_eol(p);
                    if (!first_p) {
                        dispatch_scan_event(p, tEMBDOC);
                    }
                    first_p = FALSE;
                    c = nextc(p);
                    if (c == -1) {
                        compile_error(p, "embedded document meets end of file");
                        return END_OF_INPUT;
                    }
                    if (c == '=' && word_match_p(p, "end", 3)) {
                        break;
                    }
                    pushback(p, c);
                }
                lex_goto_eol(p);
                dispatch_scan_event(p, tEMBDOC_END);
                goto retry;
            }
        }

        SET_LEX_STATE(IS_AFTER_OPERATOR() ? EXPR_ARG : EXPR_BEG);
        if ((c = nextc(p)) == '=') {
            if ((c = nextc(p)) == '=') {
                return tEQQ;
            }
            pushback(p, c);
            return tEQ;
        }
        if (c == '~') {
            return tMATCH;
        }
        else if (c == '>') {
            return tASSOC;
        }
        pushback(p, c);
        return '=';

      case '<':
        c = nextc(p);
        if (c == '<' &&
            !IS_lex_state(EXPR_DOT | EXPR_CLASS) &&
            !IS_END() &&
            (!IS_ARG() || IS_lex_state(EXPR_LABELED) || space_seen)) {
            enum  yytokentype token = heredoc_identifier(p);
            if (token) return token < 0 ? 0 : token;
        }
        if (IS_AFTER_OPERATOR()) {
            SET_LEX_STATE(EXPR_ARG);
        }
        else {
            if (IS_lex_state(EXPR_CLASS))
                p->command_start = TRUE;
            SET_LEX_STATE(EXPR_BEG);
        }
        if (c == '=') {
            if ((c = nextc(p)) == '>') {
                return tCMP;
            }
            pushback(p, c);
            return tLEQ;
        }
        if (c == '<') {
            if ((c = nextc(p)) == '=') {
                set_yylval_id(idLTLT);
                SET_LEX_STATE(EXPR_BEG);
                return tOP_ASGN;
            }
            pushback(p, c);
            return warn_balanced((enum ruby_method_ids)tLSHFT, "<<", "here document");
        }
        pushback(p, c);
        return '<';

      case '>':
        SET_LEX_STATE(IS_AFTER_OPERATOR() ? EXPR_ARG : EXPR_BEG);
        if ((c = nextc(p)) == '=') {
            return tGEQ;
        }
        if (c == '>') {
            if ((c = nextc(p)) == '=') {
                set_yylval_id(idGTGT);
                SET_LEX_STATE(EXPR_BEG);
                return tOP_ASGN;
            }
            pushback(p, c);
            return tRSHFT;
        }
        pushback(p, c);
        return '>';

      case '"':
        label = (IS_LABEL_POSSIBLE() ? str_label : 0);
        p->lex.strterm = NEW_STRTERM(str_dquote | label, '"', 0);
        p->lex.ptok = p->lex.pcur-1;
        return tSTRING_BEG;

      case '`':
        if (IS_lex_state(EXPR_FNAME)) {
            SET_LEX_STATE(EXPR_ENDFN);
            return c;
        }
        if (IS_lex_state(EXPR_DOT)) {
            if (cmd_state)
                SET_LEX_STATE(EXPR_CMDARG);
            else
                SET_LEX_STATE(EXPR_ARG);
            return c;
        }
        p->lex.strterm = NEW_STRTERM(str_xquote, '`', 0);
        return tXSTRING_BEG;

      case '\'':
        label = (IS_LABEL_POSSIBLE() ? str_label : 0);
        p->lex.strterm = NEW_STRTERM(str_squote | label, '\'', 0);
        p->lex.ptok = p->lex.pcur-1;
        return tSTRING_BEG;

      case '?':
        return parse_qmark(p, space_seen);

      case '&':
        if ((c = nextc(p)) == '&') {
            SET_LEX_STATE(EXPR_BEG);
            if ((c = nextc(p)) == '=') {
                set_yylval_id(idANDOP);
                SET_LEX_STATE(EXPR_BEG);
                return tOP_ASGN;
            }
            pushback(p, c);
            return tANDOP;
        }
        else if (c == '=') {
            set_yylval_id('&');
            SET_LEX_STATE(EXPR_BEG);
            return tOP_ASGN;
        }
        else if (c == '.') {
            set_yylval_id(idANDDOT);
            SET_LEX_STATE(EXPR_DOT);
            return tANDDOT;
        }
        pushback(p, c);
        if (IS_SPCARG(c)) {
            if ((c != ':') ||
                (c = peekc_n(p, 1)) == -1 ||
                !(c == '\'' || c == '"' ||
                  is_identchar(p, (p->lex.pcur+1), p->lex.pend, p->enc))) {
                rb_warning0("'&' interpreted as argument prefix");
            }
            c = tAMPER;
        }
        else if (IS_BEG()) {
            c = tAMPER;
        }
        else {
            c = warn_balanced('&', "&", "argument prefix");
        }
        SET_LEX_STATE(IS_AFTER_OPERATOR() ? EXPR_ARG : EXPR_BEG);
        return c;

      case '|':
        if ((c = nextc(p)) == '|') {
            SET_LEX_STATE(EXPR_BEG);
            if ((c = nextc(p)) == '=') {
                set_yylval_id(idOROP);
                SET_LEX_STATE(EXPR_BEG);
                return tOP_ASGN;
            }
            pushback(p, c);
            if (IS_lex_state_for(last_state, EXPR_BEG)) {
                c = '|';
                pushback(p, '|');
                return c;
            }
            return tOROP;
        }
        if (c == '=') {
            set_yylval_id('|');
            SET_LEX_STATE(EXPR_BEG);
            return tOP_ASGN;
        }
        SET_LEX_STATE(IS_AFTER_OPERATOR() ? EXPR_ARG : EXPR_BEG|EXPR_LABEL);
        pushback(p, c);
        return '|';

      case '+':
        c = nextc(p);
        if (IS_AFTER_OPERATOR()) {
            SET_LEX_STATE(EXPR_ARG);
            if (c == '@') {
                return tUPLUS;
            }
            pushback(p, c);
            return '+';
        }
        if (c == '=') {
            set_yylval_id('+');
            SET_LEX_STATE(EXPR_BEG);
            return tOP_ASGN;
        }
        if (IS_BEG() || (IS_SPCARG(c) && arg_ambiguous(p, '+'))) {
            SET_LEX_STATE(EXPR_BEG);
            pushback(p, c);
            if (c != -1 && ISDIGIT(c)) {
                return parse_numeric(p, '+');
            }
            return tUPLUS;
        }
        SET_LEX_STATE(EXPR_BEG);
        pushback(p, c);
        return warn_balanced('+', "+", "unary operator");

      case '-':
        c = nextc(p);
        if (IS_AFTER_OPERATOR()) {
            SET_LEX_STATE(EXPR_ARG);
            if (c == '@') {
                return tUMINUS;
            }
            pushback(p, c);
            return '-';
        }
        if (c == '=') {
            set_yylval_id('-');
            SET_LEX_STATE(EXPR_BEG);
            return tOP_ASGN;
        }
        if (c == '>') {
            SET_LEX_STATE(EXPR_ENDFN);
            yylval.num = p->lex.lpar_beg;
            p->lex.lpar_beg = p->lex.paren_nest;
            return tLAMBDA;
        }
        if (IS_BEG() || (IS_SPCARG(c) && arg_ambiguous(p, '-'))) {
            SET_LEX_STATE(EXPR_BEG);
            pushback(p, c);
            if (c != -1 && ISDIGIT(c)) {
                return tUMINUS_NUM;
            }
            return tUMINUS;
        }
        SET_LEX_STATE(EXPR_BEG);
        pushback(p, c);
        return warn_balanced('-', "-", "unary operator");

      case '.': {
        int is_beg = IS_BEG();
        SET_LEX_STATE(EXPR_BEG);
        if ((c = nextc(p)) == '.') {
            if ((c = nextc(p)) == '.') {
                if (p->ctxt.in_argdef || IS_LABEL_POSSIBLE()) {
                    SET_LEX_STATE(EXPR_ENDARG);
                    return tBDOT3;
                }
                if (p->lex.paren_nest == 0 && looking_at_eol_p(p)) {
                    rb_warn0("... at EOL, should be parenthesized?");
                }
                return is_beg ? tBDOT3 : tDOT3;
            }
            pushback(p, c);
            return is_beg ? tBDOT2 : tDOT2;
        }
        pushback(p, c);
        if (c != -1 && ISDIGIT(c)) {
            char prev = p->lex.pcur-1 > p->lex.pbeg ? *(p->lex.pcur-2) : 0;
            parse_numeric(p, '.');
            if (ISDIGIT(prev)) {
                yyerror0("unexpected fraction part after numeric literal");
            }
            else {
                yyerror0("no .<digit> floating literal anymore; put 0 before dot");
            }
            set_yylval_id(idNULL);
            SET_LEX_STATE(EXPR_END);
            p->lex.ptok = p->lex.pcur;
            goto retry;
        }
        set_yylval_id('.');
        SET_LEX_STATE(EXPR_DOT);
        return '.';
      }

      case '0': case '1': case '2': case '3': case '4':
      case '5': case '6': case '7': case '8': case '9':
        return parse_numeric(p, c);

      case ')':
        COND_POP();
        CMDARG_POP();
        SET_LEX_STATE(EXPR_ENDFN);
        p->lex.paren_nest--;
        return c;

      case ']':
        COND_POP();
        CMDARG_POP();
        SET_LEX_STATE(EXPR_END);
        p->lex.paren_nest--;
        return c;

      case '}':
        /* tSTRING_DEND does COND_POP and CMDARG_POP in the yacc's rule */
        if (!p->lex.brace_nest--) return tSTRING_DEND;
        COND_POP();
        CMDARG_POP();
        SET_LEX_STATE(EXPR_END);
        p->lex.paren_nest--;
        return c;

      case ':':
        c = nextc(p);
        if (c == ':') {
            if (IS_BEG() || IS_lex_state(EXPR_CLASS) || IS_SPCARG(-1)) {
                SET_LEX_STATE(EXPR_BEG);
                return tCOLON3;
            }
            set_yylval_id(idCOLON2);
            SET_LEX_STATE(EXPR_DOT);
            return tCOLON2;
        }
        if (IS_END() || ISSPACE(c) || c == '#') {
            pushback(p, c);
            c = warn_balanced(':', ":", "symbol literal");
            SET_LEX_STATE(EXPR_BEG);
            return c;
        }
        switch (c) {
          case '\'':
            p->lex.strterm = NEW_STRTERM(str_ssym, c, 0);
            break;
          case '"':
            p->lex.strterm = NEW_STRTERM(str_dsym, c, 0);
            break;
          default:
            pushback(p, c);
            break;
        }
        SET_LEX_STATE(EXPR_FNAME);
        return tSYMBEG;

      case '/':
        if (IS_BEG()) {
            p->lex.strterm = NEW_STRTERM(str_regexp, '/', 0);
            return tREGEXP_BEG;
        }
        if ((c = nextc(p)) == '=') {
            set_yylval_id('/');
            SET_LEX_STATE(EXPR_BEG);
            return tOP_ASGN;
        }
        pushback(p, c);
        if (IS_SPCARG(c)) {
            p->lex.strterm = NEW_STRTERM(str_regexp, '/', 0);
            return tREGEXP_BEG;
        }
        SET_LEX_STATE(IS_AFTER_OPERATOR() ? EXPR_ARG : EXPR_BEG);
        return warn_balanced('/', "/", "regexp literal");

      case '^':
        if ((c = nextc(p)) == '=') {
            set_yylval_id('^');
            SET_LEX_STATE(EXPR_BEG);
            return tOP_ASGN;
        }
        SET_LEX_STATE(IS_AFTER_OPERATOR() ? EXPR_ARG : EXPR_BEG);
        pushback(p, c);
        return '^';

      case ';':
        SET_LEX_STATE(EXPR_BEG);
        p->command_start = TRUE;
        return ';';

      case ',':
        SET_LEX_STATE(EXPR_BEG|EXPR_LABEL);
        return ',';

      case '~':
        if (IS_AFTER_OPERATOR()) {
            if ((c = nextc(p)) != '@') {
                pushback(p, c);
            }
            SET_LEX_STATE(EXPR_ARG);
        }
        else {
            SET_LEX_STATE(EXPR_BEG);
        }
        return '~';

      case '(':
        if (IS_BEG()) {
            c = tLPAREN;
        }
        else if (!space_seen) {
            /* foo( ... ) => method call, no ambiguity */
        }
        else if (IS_ARG() || IS_lex_state_all(EXPR_END|EXPR_LABEL)) {
            c = tLPAREN_ARG;
        }
        else if (IS_lex_state(EXPR_ENDFN) && !lambda_beginning_p()) {
            rb_warning0("parentheses after method name is interpreted as "
                        "an argument list, not a decomposed argument");
        }
        p->lex.paren_nest++;
        COND_PUSH(0);
        CMDARG_PUSH(0);
        SET_LEX_STATE(EXPR_BEG|EXPR_LABEL);
        return c;

      case '[':
        p->lex.paren_nest++;
        if (IS_AFTER_OPERATOR()) {
            if ((c = nextc(p)) == ']') {
                p->lex.paren_nest--;
                SET_LEX_STATE(EXPR_ARG);
                if ((c = nextc(p)) == '=') {
                    return tASET;
                }
                pushback(p, c);
                return tAREF;
            }
            pushback(p, c);
            SET_LEX_STATE(EXPR_ARG|EXPR_LABEL);
            return '[';
        }
        else if (IS_BEG()) {
            c = tLBRACK;
        }
        else if (IS_ARG() && (space_seen || IS_lex_state(EXPR_LABELED))) {
            c = tLBRACK;
        }
        SET_LEX_STATE(EXPR_BEG|EXPR_LABEL);
        COND_PUSH(0);
        CMDARG_PUSH(0);
        return c;

      case '{':
        ++p->lex.brace_nest;
        if (lambda_beginning_p())
            c = tLAMBEG;
        else if (IS_lex_state(EXPR_LABELED))
            c = tLBRACE;      /* hash */
        else if (IS_lex_state(EXPR_ARG_ANY | EXPR_END | EXPR_ENDFN))
            c = '{';          /* block (primary) */
        else if (IS_lex_state(EXPR_ENDARG))
            c = tLBRACE_ARG;  /* block (expr) */
        else
            c = tLBRACE;      /* hash */
        if (c != tLBRACE) {
            p->command_start = TRUE;
            SET_LEX_STATE(EXPR_BEG);
        }
        else {
            SET_LEX_STATE(EXPR_BEG|EXPR_LABEL);
        }
        ++p->lex.paren_nest;  /* after lambda_beginning_p() */
        COND_PUSH(0);
        CMDARG_PUSH(0);
        return c;

      case '\\':
        c = nextc(p);
        if (c == '\n') {
            space_seen = 1;
            dispatch_scan_event(p, tSP);
            goto retry; /* skip \\n */
        }
        if (c == ' ') return tSP;
        if (ISSPACE(c)) return c;
        pushback(p, c);
        return '\\';

      case '%':
        return parse_percent(p, space_seen, last_state);

      case '$':
        return parse_gvar(p, last_state);

      case '@':
        return parse_atmark(p, last_state);

      case '_':
        if (was_bol(p) && whole_match_p(p, "__END__", 7, 0)) {
            p->ruby__end__seen = 1;
            p->eofp = 1;
            lex_goto_eol(p);
            dispatch_scan_event(p, k__END__);
            return END_OF_INPUT;
        }
        newtok(p);
        break;

      default:
        if (!parser_is_identchar(p)) {
            compile_error(p, "Invalid char '\\x%02X' in expression", c);
            token_flush(p);
            goto retry;
        }

        newtok(p);
        break;
    }

    return parse_ident(p, c, cmd_state);
}

static enum yytokentype
yylex(YYSTYPE *lval, YYLTYPE *yylloc, struct parser_params *p)
{
    enum yytokentype t;

    p->lval = lval;
    lval->node = 0;
    p->prism->literal = P3_NONE;
    p->yylloc = yylloc;

    t = parser_yylex(p);

    if (has_delayed_token(p))
        dispatch_delayed_token(p, t);
    else if (t != END_OF_INPUT)
        dispatch_scan_event(p, t);
    if (t == END_OF_INPUT) {
        token_flush(p);
        RUBY_SET_YYLLOC_OF_NONE(*p->yylloc);
    }

    return t;
}

#define LVAR_USED ((ID)1 << (sizeof(ID) * CHAR_BIT - 1))

static pm_node_t *
newline_node(pm_node_t *node)
{
    if (node) {
        node->flags |= PM_NODE_FLAG_NEWLINE;
    }
    return node;
}

static uint32_t
statement_end_offset(const YYLTYPE *terms, bool semicolon)
{
    /* In parse.y, the newline term ends at its start. */
    return terms->length && !semicolon ? terms->start : PM_LOCATION_END(terms);
}

static pm_location_t
statement_location(const pm_node_t *node)
{
    switch (node->type) {
      case PM_BEGIN_NODE:
        return ((const struct parse3_begin *)node)->statement_location;
      case PM_PARENTHESES_NODE:
        return ((const struct parse3_parentheses *)node)->statement_location;
      default:
        return node->location;
    }
}

static pm_node_t *
block_append(struct parser_params *p, pm_node_t *statements, pm_node_t *statement, bool first,
             bool preceding_semicolon)
{
    struct parse3_data *q = p->prism;
    pm_statements_node_t *n = (pm_statements_node_t *)statements;
    pm_node_t *child = statement;
    if (child) {
        if (n->body.size) {
            pm_node_type_t type = n->body.nodes[n->body.size - 1]->type;
            if (type == PM_RETURN_NODE || type == PM_BREAK_NODE || type == PM_NEXT_NODE || type == PM_REDO_NODE || type == PM_RETRY_NODE)
                rb_warning0L(parse3_node_line(p, child), "statement not reached");
        }
        if (!n->body.size && preceding_semicolon)
            n->base.flags |= PM_STATEMENTS_FLAGS_LEADING_SEMICOLON;
        struct parse3_statements *building = (struct parse3_statements *)n;
        pm_location_t tail = statement_location(child);
        /* Keep the empty head's location when it preceded the first statement. */
        building->statement_location = first ? tail :
            location_span(building->statement_location.start, PM_LOCATION_END(&tail));
        pm_scratch_node_list_append(q->arena, &building->body, child);
        n->body = (pm_node_list_t){building->body.size, building->body.nodes};
        n->base.location = p3_join(n->base.location, child->location);
    }
    return statements;
}

/* append item to the list */
static struct p3_sequence *
list_append(struct parser_params *p, struct p3_sequence *list, p3_value_t item, const YYLTYPE *location)
{
    p3_sequence_push(p, p3_from_sequence(list), item);
    return list;
}


static pm_visit_result_t
freeze_concatenated_string(const pm_node_t *raw, void *opaque)
{
    pm_node_t *node = (pm_node_t *)raw;
    if (node->type == PM_STRING_NODE) {
        node->flags = (node->flags | PM_STRING_FLAGS_FROZEN) & ~PM_STRING_FLAGS_MUTABLE;
    }
    return node->type == PM_INTERPOLATED_STRING_NODE ? PM_VISIT_DESCEND : PM_VISIT_SKIP;
}

/* concat two string literals */
static pm_node_t *
literal_concat(struct parser_params *p, pm_node_t *left, pm_node_t *right, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_interpolated_string_node_t *n = NEW_PM_NODE(interpolated_string, INTERPOLATED_STRING, loc);
    if (left && left->type == PM_INTERPOLATED_STRING_NODE &&
        !((pm_interpolated_string_node_t *)left)->opening_loc.length &&
        !((pm_interpolated_string_node_t *)left)->closing_loc.length) {
        pm_node_list_t *parts = &((pm_interpolated_string_node_t *)left)->parts;
        for (uint32_t i = 0; i < parts->size; i++)
            pm_node_list_append(q->arena, &n->parts, parts->nodes[i]);
    }
    else if (left)
        pm_node_list_append(q->arena, &n->parts, left);
    if (right)
        pm_node_list_append(q->arena, &n->parts, right);
    pm_visit_child_nodes(&n->base, freeze_concatenated_string, NULL);
    return (pm_node_t *)n;
}


static pm_node_t *
call_bin_op(struct parser_params *p, pm_node_t *recv, ID id, pm_node_t *arg1,
                const YYLTYPE *op_loc, const YYLTYPE *loc)
{
    struct parse3_data *q = p->prism;
    pm_call_node_t *expr;

    value_expr(p, recv);
    value_expr(p, arg1);
    expr = NEW_PM_NODE(call, CALL, p3_join(recv->location, arg1->location));
    expr->receiver = recv;
    expr->name = p3_name(q, id);
    expr->arguments = p3_args(q, p3_from_node(arg1));
    expr->message_loc = *op_loc;
    if (recv->type == PM_SELF_NODE)
        expr->base.flags |= PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY;
    return (pm_node_t *)expr;
}

static pm_node_t *
call_uni_op(struct parser_params *p, ID operator, pm_node_t *value, const YYLTYPE *location,
            const YYLTYPE *operator_loc, const YYLTYPE *opening, const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    value_expr(p, value);
    const char *op = rb_id2name(operator);
    pm_call_node_t *n =
        p3_call(q, value, operator == idNOT ? '!' : operator, P3_NONE, loc);
    if (!value && strcmp(op, "not") == 0) {
        struct parse3_parentheses *parens = (struct parse3_parentheses *)
            p3_alloc(q, PM_PARENTHESES_NODE, sizeof(*parens), loc);
        pm_parentheses_node_t *empty = &parens->node;
        empty->opening_loc = optional_location(opening);
        empty->closing_loc = optional_location(closing);
        empty->base.location = p3_join(empty->opening_loc, empty->closing_loc);
        parens->statement_location = empty->base.location;
        n->receiver = &empty->base;
        n->base.flags = 0;
    }
    n->message_loc = *operator_loc;
    if (strcmp(op, "not") == 0 && value) {
        n->opening_loc = optional_location(opening);
        n->closing_loc = optional_location(closing);
    }
    return (pm_node_t *)n;
}


static pm_node_t *
new_command_qcall(struct parser_params *p, ID atype, pm_node_t *recv, ID mid, struct p3_sequence *args,
                  pm_block_node_t *block, const YYLTYPE *op_loc, const YYLTYPE *loc, const YYLTYPE *call_op_loc)
{
    pm_node_t *ret = new_call(p, recv, atype, mid, args, loc, call_op_loc, op_loc);
    if (block) {
        block_dup_check(p, ret, block);
        ret = method_add_block(p, ret, block, loc);
    }
    return ret;
}

static pm_node_t *
method_add_block(struct parser_params *p, pm_node_t *call, pm_block_node_t *block, const YYLTYPE *location)
{
    pm_node_t *n = call;
    if (n->type == PM_CALL_NODE)
        ((pm_call_node_t *)n)->block = &block->base;
    else if (n->type == PM_SUPER_NODE)
        ((pm_super_node_t *)n)->block = &block->base;
    else if (n->type == PM_FORWARDING_SUPER_NODE)
        ((pm_forwarding_super_node_t *)n)->block = block;
    n->location = p3_join(n->location, block->base.location);
    return call;
}

static pm_node_t *
command_add_block(struct parser_params *p, pm_node_t *call, pm_block_node_t *block, const YYLTYPE *location)
{
    pm_arguments_node_t *arguments;
    switch (call->type) {
      case PM_YIELD_NODE:
        compile_error(p, "block given to yield");
        return call;
      case PM_RETURN_NODE:
        arguments = ((pm_return_node_t *)call)->arguments;
        break;
      case PM_BREAK_NODE:
        arguments = ((pm_break_node_t *)call)->arguments;
        break;
      case PM_NEXT_NODE:
        arguments = ((pm_next_node_t *)call)->arguments;
        break;
      case PM_REDO_NODE:
        compile_error(p, "command_add_block: unexpected node: NODE_REDO");
        return call;
      case PM_RETRY_NODE:
        compile_error(p, "command_add_block: unexpected node: NODE_RETRY");
        return call;
      default:
        block_dup_check(p, call, block);
        return method_add_block(p, call, block, location);
    }
    RUBY_ASSERT(arguments && arguments->arguments.size, "no argument %s with do_block", pm_node_type(call->type));
    pm_node_t **body = &arguments->arguments.nodes[arguments->arguments.size - 1];
    *body = command_add_block(p, *body, block, location);
    call->location = p3_join(call->location, block->base.location);
    return call;
}

static rb_parser_string_t
regexp_string(struct parser_params *p, const pm_string_t *unescaped, int options)
{
    rb_encoding *enc = p->enc;
    rb_encoding *option_enc = 0;

    switch (RE_OPTION_ENCODING_IDX(options)) {
      case 'e':
        option_enc = rb_enc_find("EUC-JP");
        break;
      case 's':
        option_enc = rb_enc_find("Windows-31J");
        break;
      case 'u':
        option_enc = rb_utf8_encoding();
        break;
      default:
        if (RE_OPTION_ENCODING_NONE(options)) option_enc = rb_ascii8bit_encoding();
        else if (rb_is_usascii_enc(enc)) enc = rb_ascii8bit_encoding();
        break;
    }

    rb_parser_string_t string = {
        .ptr = (char *)pm_string_source(unescaped),
        .len = pm_string_length(unescaped),
        .enc = enc,
    };
    if (option_enc && (string.len == 0 || rb_parser_is_ascii_string(p, &string))) {
        rb_parser_string_set_encoding(&string, option_enc);
    }
    return string;
}

#ifdef RIPPER
static VALUE
ripper_regexp_value(rb_parser_string_t *string, int options)
{
    /* Use the same exported compiler entry point as parse.y's Ripper. */
    rb_node_regx_t node = { .string = string, .options = options & RE_OPTION_MASK };
    return rb_node_regx_string_val(&node.node);
}
#else
VALUE
rb_parser_reg_compile_at(VALUE str, int options, const char *sourcefile, int sourceline)
{
    return rb_reg_compile(str, options, sourcefile, sourceline);
}
#endif

static VALUE
reg_compile(struct parser_params *p, const pm_string_t *unescaped, int options)
{
    VALUE err = rb_errinfo();
    rb_parser_string_t string = regexp_string(p, unescaped, options);
    VALUE re = rb_parser_reg_compile_at(rb_str_new_parser_string(&string), options & RE_OPTION_MASK,
                                        p->ruby_sourcefile, p->ruby_sourceline);
    if (NIL_P(re)) {
        VALUE m = rb_attr_get(rb_errinfo(), idMesg);
        rb_set_errinfo(err);
        compile_error(p, "%"PRIsVALUE, m);
        return Qnil;
    }
    return re;
}

static pm_node_t*
match_op(struct parser_params *p, pm_node_t *node1, pm_node_t *node2, const YYLTYPE *op_loc, const YYLTYPE *loc)
{
    pm_call_node_t *call;

    call = (pm_call_node_t *)call_bin_op(p, node1, idEqTilde, node2, op_loc, loc);
    if (node1->type == PM_REGULAR_EXPRESSION_NODE) {
        const struct p3_regexp_literal *regexp = (const struct p3_regexp_literal *)node1;
#ifdef RIPPER
        rb_parser_string_t string = regexp_string(p, &regexp->node.unescaped, regexp->options);
        if (NIL_P(ripper_regexp_value(&string, regexp->options))) return &call->base;
#else
        if (regexp->onig_error) return &call->base;
#endif
    }
    switch (node1->type) {
      case PM_INTERPOLATED_REGULAR_EXPRESSION_NODE:
      case PM_REGULAR_EXPRESSION_NODE:
        {
            const pm_regexp_match_t *match = p3_regexp(p, node1, true);
            if (match) {
                return p3_match_write(p, call, match);
            }
        }
        break;
    }

    return &call->base;
}

# if WARN_PAST_SCOPE
static int
past_dvar_p(struct parser_params *p, ID id)
{
    struct vtable *past = p->lvtbl->past;
    while (past) {
        if (vtable_included(past, id)) return 1;
        past = past->prev;
    }
    return 0;
}
# endif


static pm_node_t *
new_defined(struct parser_params *p, pm_node_t *value, const YYLTYPE *location, const YYLTYPE *keyword,
            const YYLTYPE *opening, const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_defined_node_t *n = NEW_PM_NODE(defined, DEFINED, loc);
    n->value = value;
    n->keyword_loc = *keyword;
    n->lparen_loc = optional_location(opening);
    n->rparen_loc = optional_location(closing);
    return (pm_node_t *)n;
}

static pm_node_t *
new_kw_arg(struct parser_params *p, ID name, pm_node_t *value,
           const YYLTYPE *location, const YYLTYPE *name_location)
{
    struct parse3_data *q = p->prism;
    pm_constant_id_t id = p3_name(q, name);
    if (value) {
        pm_optional_keyword_parameter_node_t *node = NEW_PM_NODE(optional_keyword_parameter, OPTIONAL_KEYWORD_PARAMETER, *location);
        node->name = id;
        node->name_loc = *name_location;
        node->value = value;
        return &node->base;
    }
    pm_required_keyword_parameter_node_t *node = NEW_PM_NODE(required_keyword_parameter, REQUIRED_KEYWORD_PARAMETER, *name_location);
    node->name = id;
    node->name_loc = *name_location;
    return &node->base;
}

#ifdef RIPPER
static int
id_is_var(struct parser_params *p, ID id)
{
    if (is_notop_id(id)) {
        switch (id & ID_SCOPE_MASK) {
          case ID_GLOBAL: case ID_INSTANCE: case ID_CONST: case ID_CLASS:
            return 1;
          case ID_LOCAL:
            if (dyna_in_block(p)) {
                if (NUMPARAM_ID_P(id) || dvar_defined(p, id)) return 1;
            }
            if (local_id(p, id)) return 1;
            /* method call without arguments */
            return 0;
        }
    }
    compile_error(p, "identifier %"PRIsVALUE" is not valid to get", rb_id2str(id));
    return 0;
}

#endif

static inline enum lex_state_e
parser_set_lex_state(struct parser_params *p, enum lex_state_e ls, int line)
{
    if (p->debug) {
        ls = parse3_trace_lex_state(p, p->lex.state, ls, line);
    }
    return p->lex.state = ls;
}


static void
flush_debug_buffer(struct parser_params *p, VALUE out, VALUE str)
{
    VALUE mesg = p->debug_buffer;

    if (!NIL_P(mesg) && RSTRING_LEN(mesg)) {
        p->debug_buffer = Qnil;
        rb_io_puts(1, &mesg, out);
    }
    if (!NIL_P(str) && RSTRING_LEN(str)) {
        rb_io_write(p->debug_output, str);
    }
}

static const char rb_parser_lex_state_names[][8] = {
    "BEG",    "END",    "ENDARG", "ENDFN",  "ARG",
    "CMDARG", "MID",    "FNAME",  "DOT",    "CLASS",
    "LABEL",  "LABELED","FITEM",
};

static VALUE
append_lex_state_name(struct parser_params *p, enum lex_state_e state, VALUE buf)
{
    int i, sep = 0;
    unsigned int mask = 1;
    static const char none[] = "NONE";

    for (i = 0; i < EXPR_MAX_STATE; ++i, mask <<= 1) {
        if ((unsigned)state & mask) {
            if (sep) {
                rb_str_cat(buf, "|", 1);
            }
            sep = 1;
            rb_str_cat_cstr(buf, rb_parser_lex_state_names[i]);
        }
    }
    if (!sep) {
        rb_str_cat(buf, none, sizeof(none)-1);
    }
    return buf;
}

static enum lex_state_e
parse3_trace_lex_state(struct parser_params *p, enum lex_state_e from,
                          enum lex_state_e to, int line)
{
    VALUE mesg;
    mesg = rb_str_new_cstr("lex_state: ");
    append_lex_state_name(p, from, mesg);
    rb_str_cat_cstr(mesg, " -> ");
    append_lex_state_name(p, to, mesg);
    rb_str_catf(mesg, " at line %d\n", line);
    flush_debug_buffer(p, p->debug_output, mesg);
    return to;
}

static VALUE
parse3_lex_state_name(struct parser_params *p, enum lex_state_e state)
{
    return rb_str_to_interned_str(append_lex_state_name(p, state, rb_str_new(0, 0)));
}

static void
append_bitstack_value(struct parser_params *p, stack_type stack, VALUE mesg)
{
    if (stack == 0) {
        rb_str_cat_cstr(mesg, "0");
    }
    else {
        stack_type mask = (stack_type)1U << (CHAR_BIT * sizeof(stack_type) - 1);
        for (; mask && !(stack & mask); mask >>= 1) continue;
        for (; mask; mask >>= 1) rb_str_cat(mesg, stack & mask ? "1" : "0", 1);
    }
}

static void
parse3_show_bitstack(struct parser_params *p, stack_type stack,
                        const char *name, int line)
{
    VALUE mesg = rb_sprintf("%s: ", name);
    append_bitstack_value(p, stack, mesg);
    rb_str_catf(mesg, " at line %d\n", line);
    flush_debug_buffer(p, p->debug_output, mesg);
}

static void
parse3_fatal(struct parser_params *p, const char *fmt, ...)
{
    va_list ap;
    VALUE mesg = rb_str_new_cstr("internal parser error: ");

    va_start(ap, fmt);
    rb_str_vcatf(mesg, fmt, ap);
    va_end(ap);
    yyerror0(RSTRING_PTR(mesg));
    RB_GC_GUARD(mesg);

    mesg = rb_str_new(0, 0);
    append_lex_state_name(p, p->lex.state, mesg);
    compile_error(p, "lex.state: %"PRIsVALUE, mesg);
    rb_str_resize(mesg, 0);
    append_bitstack_value(p, p->cond_stack, mesg);
    compile_error(p, "cond_stack: %"PRIsVALUE, mesg);
    rb_str_resize(mesg, 0);
    append_bitstack_value(p, p->cmdarg_stack, mesg);
    compile_error(p, "cmdarg_stack: %"PRIsVALUE, mesg);
    if (p->debug_output == rb_ractor_stdout())
        p->debug_output = rb_ractor_stderr();
    p->debug = TRUE;
}

static YYLTYPE *
parse3_set_location_from_strterm_heredoc(struct parser_params *p, rb_strterm_heredoc_t *here, YYLTYPE *yylloc)
{
    uint32_t base = ((struct strterm_entry *)p->lex.strterm)->heredoc_line_offset;
    uint32_t start = base + (uint32_t)(here->offset - here->quote)
        - ((uint32_t)rb_strlen_lit("<<-") - !(here->func & STR_FUNC_INDENT));
    *yylloc = location_span(start, base + (uint32_t)(here->offset + here->length + here->quote));
    return yylloc;
}

static YYLTYPE *
parse3_set_location_of_delayed_token(struct parser_params *p, YYLTYPE *yylloc)
{
    *yylloc = p->delayed.location;
    return yylloc;
}

static YYLTYPE *
parse3_set_location_of_heredoc_end(struct parser_params *p, YYLTYPE *yylloc)
{
    *yylloc = current_location(p, p->lex.ptok, p->lex.pend);
    return yylloc;
}

static YYLTYPE *
parse3_set_location_of_dummy_end(struct parser_params *p, YYLTYPE *yylloc)
{
    yylloc->length = 0;

    return yylloc;
}

static YYLTYPE *
parse3_set_location_of_none(struct parser_params *p, YYLTYPE *yylloc)
{
    *yylloc = current_location(p, p->lex.ptok, p->lex.ptok);
    return yylloc;
}

static YYLTYPE *
parse3_set_location(struct parser_params *p, YYLTYPE *yylloc)
{
    *yylloc = current_location(p, p->lex.ptok, p->lex.pcur);
    return yylloc;
}

static void
parse3_printf(struct parser_params *p, const char *fmt, ...)
{
    va_list ap;
    VALUE mesg = p->debug_buffer;

    if (NIL_P(mesg)) p->debug_buffer = mesg = rb_str_new(0, 0);
    va_start(ap, fmt);
    rb_str_vcatf(mesg, fmt, ap);
    va_end(ap);
    if (RSTRING_LEN(mesg) && RSTRING_END(mesg)[-1] == '\n') {
        rb_io_write(p->debug_output, mesg);
        p->debug_buffer = Qnil;
    }
}

static int
assignable0(struct parser_params *p, ID id, const char **err, uint32_t *depth)
{
    if (!id) return -1;
    switch (id) {
      case keyword_self:
        *err = "Can't change the value of self";
        return -1;
      case keyword_nil:
        *err = "Can't assign to nil";
        return -1;
      case keyword_true:
        *err = "Can't assign to true";
        return -1;
      case keyword_false:
        *err = "Can't assign to false";
        return -1;
      case keyword__FILE__:
        *err = "Can't assign to __FILE__";
        return -1;
      case keyword__LINE__:
        *err = "Can't assign to __LINE__";
        return -1;
      case keyword__ENCODING__:
        *err = "Can't assign to __ENCODING__";
        return -1;
    }
    int type = id_type(id);
    switch (type) {
      case ID_LOCAL:
      default:
        /* Recovery can supply an operator ID with a negative id_type. */
        if (dyna_in_block(p)) {
            if (p->max_numparam > NO_PARAM && NUMPARAM_ID_P(id)) {
                compile_error(p, "Can't assign to numbered parameter _%d", NUMPARAM_ID_TO_IDX(id));
                return -1;
            }
            if (numparam_name(p, id)) return -1;
            if (dvar_defined(p, id) || local_id(p, id)) return ID_LOCAL;
            dyna_var(p, id);
        }
        else {
            if (local_id(p, id)) return ID_LOCAL;
            local_var(p, id);
        }
        /* An outer declaration later in the source must not capture this local. */
        *depth = UINT32_MAX;
        return ID_LOCAL;
      case ID_GLOBAL:
      case ID_INSTANCE:
      case ID_CLASS:
        return type;
      case ID_CONST:
        if (!p->ctxt.in_def) return type;
        *err = "dynamic constant assignment";
        return -1;
    }
}

static pm_node_t *
assignable(struct parser_params *p, ID id, const YYLTYPE *location)
{
    const char *err = 0;
    uint32_t depth = 0;
    int type = assignable0(p, id, &err, &depth);
    if (!id) return 0;
    if (type >= 0) return p3_reference(p, id, type, true, depth, *location);

#ifndef RIPPER
    if (err) yyerror1(location, err);
#else
    if (err) set_value(assign_error(p, err, p->s_lvalue));
#endif
    return NEW_ERROR(location);
}

static int
is_private_local_id(struct parser_params *p, ID name)
{
    VALUE s;
    if (name == idUScore) return 1;
    if (!is_local_id(name)) return 0;
    s = rb_id2str(name);
    if (!s) return 0;
    return RSTRING_PTR(s)[0] == '_';
}

static int
shadowing_lvar_0(struct parser_params *p, ID name)
{
    if (dyna_in_block(p)) {
        if (dvar_curr(p, name)) {
            if (is_private_local_id(p, name)) return 1;
            yyerror0("duplicated argument name");
        }
        else if (dvar_defined(p, name) || local_id(p, name)) {
            vtable_add(p->lvtbl->vars, name);
            if (p->lvtbl->used) {
                vtable_add(p->lvtbl->used, (ID)p->ruby_sourceline | LVAR_USED);
            }
            return 0;
        }
    }
    else {
        if (local_id(p, name)) {
            if (is_private_local_id(p, name)) return 1;
            yyerror0("duplicated argument name");
        }
    }
    return 1;
}

static ID
shadowing_lvar(struct parser_params *p, ID name)
{
    shadowing_lvar_0(p, name);
    return name;
}

static void
new_bv(struct parser_params *p, ID name)
{
    if (!name) return;
    if (!is_local_id(name)) {
        compile_error(p, "invalid local variable - %"PRIsVALUE,
                      rb_id2str(name));
        return;
    }
    if (!shadowing_lvar_0(p, name)) return;
    dyna_var(p, name);
    ID *vidp = 0;
    if (dvar_defined_ref(p, name, &vidp, NULL)) {
        if (vidp) *vidp |= LVAR_USED;
    }
}


static void
block_dup_check(struct parser_params *p, pm_node_t *call, pm_block_node_t *block)
{
    pm_arguments_node_t *arguments;
    pm_node_t *existing_block;
    switch (call->type) {
      case PM_CALL_NODE:
        arguments = ((pm_call_node_t *)call)->arguments;
        existing_block = ((pm_call_node_t *)call)->block;
        break;
      case PM_SUPER_NODE:
        arguments = ((pm_super_node_t *)call)->arguments;
        existing_block = ((pm_super_node_t *)call)->block;
        break;
      default:
        arguments = NULL;
        existing_block = NULL;
        break;
    }
    bool duplicate = existing_block != NULL;
    if (!duplicate && arguments) {
        for (uint32_t i = 0; i < arguments->arguments.size; i++) {
            pm_node_type_t type = arguments->arguments.nodes[i]->type;
            if (type == PM_BLOCK_ARGUMENT_NODE || type == PM_FORWARDING_ARGUMENTS_NODE) {
                duplicate = true;
                break;
            }
        }
    }
    if (block && duplicate) {
        compile_error(p, "both block arg and actual block given");
    }
}

static VALUE
parse3_backref_error(struct parser_params *p, pm_node_t *node)
{
    pm_location_t loc = node->location;
    VALUE message = rb_sprintf("Can't set variable %.*s", (int)loc.length, RSTRING_PTR(p->prism->source) + loc.start);
#ifndef RIPPER
    parse3_compile_error(p, "%s", StringValueCStr(message));
#endif
    return message;
}

static pm_node_t *
node_assign(struct parser_params *p, p3_value_t lhs, p3_value_t rhs, enum rb_parser_shareability shareability,
            const YYLTYPE *location, const YYLTYPE *operator)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_node_t *target = p3_sequence_p(lhs) ? p3_multi_target(q, lhs, p3_vloc(lhs)) : p3_as_node(p, lhs);
    return (pm_node_t *)(p3_shareable(p, p3_write(q, target, p3_expression(q, rhs), loc, *operator),
    shareability));
}

static void
void_expr(struct parser_params *p, pm_node_t *node)
{
    const char *useless = 0;

    if (!RTEST(ruby_verbose)) return;

    if (!node) return;
    switch (node->type) {
      case PM_PARENTHESES_NODE: {
        pm_node_t *body = ((pm_parentheses_node_t *)node)->body;
        if (!body || body->type != PM_STATEMENTS_NODE)
            return;
        pm_node_list_t *statements = &((pm_statements_node_t *)body)->body;
        /* A leading semicolon accounts for an empty statement in parse.y. */
        if (statements->size != 1 || (body->flags & PM_STATEMENTS_FLAGS_LEADING_SEMICOLON))
            return;
        /* Inspect one level of parentheses without unwrapping a begin. */
        node = statements->nodes[0];
        break;
      }
      case PM_STATEMENTS_NODE: {
        pm_node_list_t *body = &((pm_statements_node_t *)node)->body;
        if (body->size) void_expr(p, body->nodes[body->size - 1]);
        return;
      }
      case PM_BEGIN_NODE: {
        pm_begin_node_t *begin = (pm_begin_node_t *)node;
        if (!begin->rescue_clause && !begin->else_clause && !begin->ensure_clause)
            void_expr(p, (pm_node_t *)begin->statements);
        return;
      }
      default:
        break;
    }

    switch (node->type) {
      case PM_CALL_NODE: {
        pm_call_node_t *call = (pm_call_node_t *)node;
        if (!call->receiver || call->call_operator_loc.length || call->opening_loc.length) break;
        const pm_constant_t *name = pm_parser_constant_at(p->prism->parser, pm_constant_id_index(call->name));
        static const char *operators[] = {
            "+", "-", "*", "/", "%", "**", "+@", "-@", "|", "^", "&", "<=>", ">", ">=", "<", "<=", "==", "!="
        };
        for (size_t i = 0; i < numberof(operators); i++) {
            if (strlen(operators[i]) == pm_constant_length(name) &&
                memcmp(operators[i], pm_constant_start(name), pm_constant_length(name)) == 0) {
                useless = operators[i];
                break;
            }
        }
        break;
      }

      case PM_LOCAL_VARIABLE_READ_NODE:
      case PM_IT_LOCAL_VARIABLE_READ_NODE:
      case PM_GLOBAL_VARIABLE_READ_NODE:
      case PM_INSTANCE_VARIABLE_READ_NODE:
      case PM_CLASS_VARIABLE_READ_NODE:
      case PM_NUMBERED_REFERENCE_READ_NODE:
      case PM_BACK_REFERENCE_READ_NODE:
        useless = "a variable";
        break;
      case PM_CONSTANT_READ_NODE:
        useless = "a constant";
        break;
      case PM_SYMBOL_NODE:
      case PM_INTERPOLATED_SYMBOL_NODE:
      case PM_SOURCE_LINE_NODE:
      case PM_SOURCE_FILE_NODE:
      case PM_SOURCE_ENCODING_NODE:
      case PM_INTEGER_NODE:
      case PM_FLOAT_NODE:
      case PM_RATIONAL_NODE:
      case PM_IMAGINARY_NODE:
      case PM_STRING_NODE:
      case PM_INTERPOLATED_STRING_NODE:
      case PM_REGULAR_EXPRESSION_NODE:
      case PM_INTERPOLATED_REGULAR_EXPRESSION_NODE:
        useless = "a literal";
        break;
      case PM_CONSTANT_PATH_NODE:
        useless = "::";
        break;
      case PM_RANGE_NODE:
        useless = node->flags & PM_RANGE_FLAGS_EXCLUDE_END ? "..." : "..";
        break;
      case PM_SELF_NODE:
        useless = "self";
        break;
      case PM_NIL_NODE:
        useless = "nil";
        break;
      case PM_TRUE_NODE:
        useless = "true";
        break;
      case PM_FALSE_NODE:
        useless = "false";
        break;
      case PM_DEFINED_NODE:
        useless = "defined?";
        break;
    }

    if (useless) {
        rb_warn1L(parse3_node_line(p, node), "possibly useless use of %s in void context", WARN_S(useless));
    }
}

/* warns useless use of block and returns the last statement node */
static pm_node_t *
void_stmts(struct parser_params *p, pm_node_t *node)
{
    if (!node || node->type != PM_STATEMENTS_NODE) return node;
    pm_node_list_t *body = &((pm_statements_node_t *)node)->body;
    if (!body->size) return NULL;
    for (uint32_t i = 0; i + 1 < body->size; i++) void_expr(p, body->nodes[i]);
    return body->nodes[body->size - 1];
}

static int
is_static_content(const pm_node_t *node)
{
    if (!node) return 1;
    const pm_node_list_t *elements;
    switch (node->type) {
      case PM_HASH_NODE:
        elements = &((const pm_hash_node_t *)node)->elements;
        break;
      case PM_ARRAY_NODE:
        elements = &((const pm_array_node_t *)node)->elements;
        break;
      case PM_ASSOC_NODE: {
        const pm_assoc_node_t *assoc = (const pm_assoc_node_t *)node;
        return is_static_content(assoc->key) && is_static_content(assoc->value);
      }
      case PM_SYMBOL_NODE:
      case PM_REGULAR_EXPRESSION_NODE:
      case PM_SOURCE_LINE_NODE:
      case PM_SOURCE_FILE_NODE:
      case PM_SOURCE_ENCODING_NODE:
      case PM_INTEGER_NODE:
      case PM_FLOAT_NODE:
      case PM_RATIONAL_NODE:
      case PM_IMAGINARY_NODE:
      case PM_STRING_NODE:
      case PM_NIL_NODE:
      case PM_TRUE_NODE:
      case PM_FALSE_NODE:
        return 1;
      default:
        return 0;
    }
    for (uint32_t i = 0; i < elements->size; i++)
        if (!is_static_content(elements->nodes[i])) return 0;
    return 1;
}

static int
assign_in_cond(struct parser_params *p, pm_node_t *node)
{
    pm_node_t *assigned;
    switch (node->type) {
      case PM_MULTI_WRITE_NODE:
        assigned = ((pm_multi_write_node_t *)node)->value;
        break;
      case PM_LOCAL_VARIABLE_WRITE_NODE:
        assigned = ((pm_local_variable_write_node_t *)node)->value;
        break;
      case PM_GLOBAL_VARIABLE_WRITE_NODE:
        assigned = ((pm_global_variable_write_node_t *)node)->value;
        break;
      case PM_INSTANCE_VARIABLE_WRITE_NODE:
        assigned = ((pm_instance_variable_write_node_t *)node)->value;
        break;
      case PM_CLASS_VARIABLE_WRITE_NODE:
        assigned = ((pm_class_variable_write_node_t *)node)->value;
        break;
      case PM_CONSTANT_WRITE_NODE:
        assigned = ((pm_constant_write_node_t *)node)->value;
        break;
      case PM_CONSTANT_PATH_WRITE_NODE:
        assigned = ((pm_constant_path_write_node_t *)node)->value;
        break;
      default:
        return 0;
    }
    if (assigned && is_static_content(assigned)) {
        rb_warn0L(parse3_node_line(p, assigned), "found '= literal' in conditional, should be ==");
    }
    return 1;
}

#define SWITCH_BY_COND_TYPE(t, w, arg) do { \
    switch (t) { \
      case COND_IN_OP: break; \
      case COND_IN_COND: rb_##w##0(arg "literal in condition"); break; \
      case COND_IN_FF: rb_##w##0(arg "literal in flip-flop"); break; \
    } \
} while (0)


static pm_node_t *
new_if(struct parser_params *p, enum p3_if_kind kind, pm_node_t *predicate_value, pm_node_t *body, pm_node_t *tail,
       const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *then_keyword, const YYLTYPE *end_keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_if_node_t *n = NEW_PM_NODE(if, IF, loc);
    if (kind == P3_ELSIF) n->base.flags |= PM_NODE_FLAG_NEWLINE;
    n->predicate = predicate_value;
    cond0(p, n->predicate, COND_IN_COND, true);
    n->statements = p3_statements(q, p3_from_node(body));
    n->subsequent = tail;
    if (kind == P3_IFOP) {
        pm_else_node_t *otherwise = NEW_PM_NODE(else, ELSE, node_location(tail));
        otherwise->statements = p3_statements(q, p3_from_node(tail));
        n->then_keyword_loc = optional_location(then_keyword);
        otherwise->else_keyword_loc = optional_location(end_keyword);
        otherwise->base.location = p3_join(otherwise->else_keyword_loc, otherwise->base.location);
        n->subsequent = &otherwise->base;
    }
    else {
        n->if_keyword_loc = optional_location(keyword);
        n->then_keyword_loc = optional_location(then_keyword);
        n->end_keyword_loc = optional_location(end_keyword);
    }
    return (pm_node_t *)n;
}

static pm_node_t *
new_unless(struct parser_params *p, enum p3_unless_kind kind, pm_node_t *predicate_value, pm_node_t *body,
           pm_node_t *tail, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *then_keyword,
           const YYLTYPE *end_keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_unless_node_t *n = NEW_PM_NODE(unless, UNLESS, loc);
    n->predicate = predicate_value;
    cond0(p, n->predicate, COND_IN_COND, true);
    n->statements = p3_statements(q, p3_from_node(body));
    n->else_clause = (pm_else_node_t *)tail;
    n->unless_keyword_loc = *keyword;
    n->then_keyword_loc = optional_location(then_keyword);
    n->end_keyword_loc = optional_location(end_keyword);
    return (pm_node_t *)n;
}

static pm_node_t*
logop(struct parser_params *p, ID id, pm_node_t *left, pm_node_t *right,
          const YYLTYPE *op_loc, const YYLTYPE *loc)
{
    struct parse3_data *q = p->prism;

    value_expr(p, left);
    if (id == idAND || id == idANDOP) {
        pm_and_node_t *op = NEW_PM_NODE(and, AND, p3_join(left->location, right->location));
        op->left = left;
        op->right = right;
        op->operator_loc = *op_loc;
        return &op->base;
    }
    else {
        pm_or_node_t *op = NEW_PM_NODE(or, OR, p3_join(left->location, right->location));
        op->left = left;
        op->right = right;
        op->operator_loc = *op_loc;
        return &op->base;
    }
}

static void
no_blockarg(struct parser_params *p, struct p3_sequence *arguments)
{
    pm_node_t *last = p3_to_node(p3_sequence_at(p3_from_sequence(arguments), -1));
    if (last && last->type == PM_BLOCK_ARGUMENT_NODE) {
        compile_error(p, "block argument should not be given");
    }
}

static struct p3_sequence *
ret_args(struct parser_params *p, struct p3_sequence *arguments)
{
    no_blockarg(p, arguments);
    return arguments;
}

static pm_node_t *
negate_lit(struct parser_params *p, pm_node_t *node, const YYLTYPE *loc)
{
    pm_node_t *number = node->type == PM_IMAGINARY_NODE ? ((pm_imaginary_node_t *)node)->numeric : node;
    switch (number->type) {
      case PM_INTEGER_NODE:
        ((pm_integer_node_t *)number)->value.negative = true;
        break;
      case PM_FLOAT_NODE:
        ((pm_float_node_t *)number)->value = -((pm_float_node_t *)number)->value;
        break;
      case PM_RATIONAL_NODE:
        ((pm_rational_node_t *)number)->numerator.negative = true;
        break;
    }
    node->location = *loc;
    number->location = node->location;
    if (node != number)
        number->location.length--;
    return node;
}

static pm_parameters_node_t *
new_args(struct parser_params *p, struct p3_sequence *pre, struct p3_sequence *opt, pm_node_t *rest,
         struct p3_sequence *post, pm_parameters_node_t *tail, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_parameters_node_t *node = tail ? tail : new_args_tail(p, NULL, NULL, NULL, location);
    node->base.location = *location;
    node->requireds = p3_parameters_list(q, p3_from_sequence(pre));
    node->optionals = p3_list(q, p3_from_sequence(opt));
    if (rest && node->keyword_rest && node->keyword_rest->type == PM_FORWARDING_PARAMETER_NODE)
        compile_error(p, "... after rest argument");
    node->rest = rest;
    node->posts = p3_parameters_list(q, p3_from_sequence(post));
    return node;
}

static pm_parameters_node_t *
new_args_tail(struct parser_params *p, struct p3_sequence *keywords, pm_node_t *kwrest, pm_node_t *block, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_parameters_node_t *node = NEW_PM_NODE(parameters, PARAMETERS, *location);
    node->keywords = p3_list(q, p3_from_sequence(keywords));
    if (kwrest && kwrest->type == PM_FORWARDING_ARGUMENTS_NODE) kwrest->type = PM_FORWARDING_PARAMETER_NODE;
    node->keyword_rest = kwrest;
    node->block = block;
    return node;
}

static const pm_string_t *
parse3_literal_string(const pm_node_t *node)
{
    switch (node->type) {
      case PM_STRING_NODE: return &((const pm_string_node_t *)node)->unescaped;
      case PM_SYMBOL_NODE: return &((const pm_symbol_node_t *)node)->unescaped;
      case PM_REGULAR_EXPRESSION_NODE: return &((const pm_regular_expression_node_t *)node)->unescaped;
      case PM_SOURCE_FILE_NODE: return &((const pm_source_file_node_t *)node)->filepath;
      default: return NULL;
    }
}

static bool
parse3_literal_equal(struct parser_params *p, const pm_node_t *left, const pm_node_t *right)
{
    if (left->type == PM_SOURCE_LINE_NODE || right->type == PM_SOURCE_LINE_NODE) {
        if (left->type == PM_SOURCE_LINE_NODE && right->type == PM_SOURCE_LINE_NODE)
            return parse3_node_line(p, left) == parse3_node_line(p, right);
        const pm_node_t *literal = left->type == PM_SOURCE_LINE_NODE ? right : left;
        const pm_node_t *line = left->type == PM_SOURCE_LINE_NODE ? left : right;
        if (literal->type != PM_INTEGER_NODE) return false;
        pm_integer_t number = pm_integer_uint64(parse3_node_line(p, line));
        return pm_integer_compare(&number, &((const pm_integer_node_t *)literal)->value) == 0;
    }
    if (left->type != right->type && !((left->type == PM_SOURCE_FILE_NODE || left->type == PM_STRING_NODE) &&
                                     (right->type == PM_SOURCE_FILE_NODE || right->type == PM_STRING_NODE))) return false;
    const pm_string_t *a = parse3_literal_string(left), *b = parse3_literal_string(right);
    if (a && left->type == PM_REGULAR_EXPRESSION_NODE && left->flags != right->flags) return false;
    if (a) return pm_string_length(a) == pm_string_length(b) &&
        memcmp(pm_string_source(a), pm_string_source(b), pm_string_length(a)) == 0;
    switch (left->type) {
      case PM_INTEGER_NODE:
        return pm_integer_compare(&((const pm_integer_node_t *)left)->value, &((const pm_integer_node_t *)right)->value) == 0;
      case PM_FLOAT_NODE:
        return ((const pm_float_node_t *)left)->value == ((const pm_float_node_t *)right)->value;
      case PM_RATIONAL_NODE: {
        const pm_rational_node_t *a = (const pm_rational_node_t *)left, *b = (const pm_rational_node_t *)right;
        return pm_integer_compare(&a->numerator, &b->numerator) == 0 &&
               pm_integer_compare(&a->denominator, &b->denominator) == 0;
      }
      case PM_IMAGINARY_NODE:
        return parse3_literal_equal(p, ((const pm_imaginary_node_t *)left)->numeric,
                                      ((const pm_imaginary_node_t *)right)->numeric);
      case PM_SOURCE_ENCODING_NODE: return true;
      default: return false;
    }
}

static VALUE
parse3_integer_value(const pm_integer_t *integer)
{
    uint32_t length;
    const uint32_t *words = pm_integer_words(integer, &length);
    int flags = INTEGER_PACK_LSWORD_FIRST | INTEGER_PACK_NATIVE_BYTE_ORDER |
                (integer->negative ? INTEGER_PACK_NEGATIVE : 0);
    return rb_integer_unpack(words, length, sizeof(uint32_t), 0, flags);
}

static VALUE
parse3_literal_value(struct parser_params *p, const pm_node_t *node)
{
    const pm_string_t *string = parse3_literal_string(node);
    if (string) {
        VALUE value = rb_enc_str_new((const char *)pm_string_source(string), pm_string_length(string), p->enc);
        if (node->type == PM_SYMBOL_NODE) return rb_str_intern(value);
        if (node->type == PM_REGULAR_EXPRESSION_NODE) {
            int flags = (node->flags & PM_REGULAR_EXPRESSION_FLAGS_IGNORE_CASE ? ONIG_OPTION_IGNORECASE : 0) |
                        (node->flags & PM_REGULAR_EXPRESSION_FLAGS_MULTI_LINE ? ONIG_OPTION_MULTILINE : 0) |
                        (node->flags & PM_REGULAR_EXPRESSION_FLAGS_EXTENDED ? ONIG_OPTION_EXTEND : 0);
            return rb_reg_new_str(value, flags);
        }
        return value;
    }
    if (node->type == PM_SOURCE_LINE_NODE) return INT2NUM(parse3_node_line(p, node));
    if (node->type == PM_SOURCE_ENCODING_NODE) return rb_enc_from_encoding(p->enc);
    if (node->type == PM_RATIONAL_NODE) {
        const pm_rational_node_t *rational = (const pm_rational_node_t *)node;
        return rb_rational_new(parse3_integer_value(&rational->numerator), parse3_integer_value(&rational->denominator));
    }
    if (node->type == PM_IMAGINARY_NODE)
        return rb_complex_new(INT2FIX(0), parse3_literal_value(p, ((const pm_imaginary_node_t *)node)->numeric));
    if (node->type == PM_FLOAT_NODE) return DBL2NUM(((const pm_float_node_t *)node)->value);
    if (node->type == PM_INTEGER_NODE) {
        VALUE text = rb_str_subseq(p->prism->source, node->location.start, node->location.length);
        return rb_str_to_inum(text, 0, false);
    }
    return Qnil;
}

struct parse3_literal_key {
    struct parser_params *parser;
    const pm_node_t *node;
    uint32_t group;
};

static int
parse3_literal_cmp(st_data_t left, st_data_t right)
{
    const struct parse3_literal_key *a = (const void *)left, *b = (const void *)right;
    return !parse3_literal_equal(a->parser, a->node, b->node);
}

static st_index_t
parse3_integer_hash(const pm_integer_t *integer)
{
    uint32_t length;
    const uint32_t *words = pm_integer_words(integer, &length);
    return st_hash(words, length * sizeof(*words), integer->negative);
}

static st_index_t
parse3_literal_hash_node(struct parser_params *p, const pm_node_t *node)
{
    const pm_string_t *string = parse3_literal_string(node);
    if (string) {
        pm_node_type_t type = node->type == PM_SOURCE_FILE_NODE ? PM_STRING_NODE : node->type;
        return st_hash(pm_string_source(string), pm_string_length(string), type);
    }
    switch (node->type) {
      case PM_INTEGER_NODE:
        return parse3_integer_hash(&((const pm_integer_node_t *)node)->value);
      case PM_FLOAT_NODE: {
        double value = ((const pm_float_node_t *)node)->value;
        if (value == 0.0) value = 0.0; /* +0.0 and -0.0 compare equally. */
        return st_hash(&value, sizeof(value), PM_FLOAT_NODE);
      }
      case PM_RATIONAL_NODE: {
        const pm_rational_node_t *rational = (const pm_rational_node_t *)node;
        st_index_t numerator = parse3_integer_hash(&rational->numerator);
        return st_hash(&numerator, sizeof(numerator), parse3_integer_hash(&rational->denominator));
      }
      case PM_IMAGINARY_NODE:
        return parse3_literal_hash_node(p, ((const pm_imaginary_node_t *)node)->numeric);
      case PM_SOURCE_LINE_NODE: {
        pm_integer_t integer = pm_integer_uint64(parse3_node_line(p, node));
        return parse3_integer_hash(&integer);
      }
      case PM_SOURCE_ENCODING_NODE:
        return PM_SOURCE_ENCODING_NODE;
      default:
        /* Dynamic keys never compare equally in parse3_literal_equal. */
        return st_numhash((st_data_t)node);
    }
}

static st_index_t
parse3_literal_hash(st_data_t value)
{
    const struct parse3_literal_key *key = (const void *)value;
    return parse3_literal_hash_node(key->parser, key->node);
}

static const struct st_hash_type parse3_literal_type = {
    parse3_literal_cmp, parse3_literal_hash
};

static int
nd_type_st_key_enable_p(const pm_node_t *node)
{
    switch (node->type) {
      case PM_INTEGER_NODE:
      case PM_FLOAT_NODE:
      case PM_RATIONAL_NODE:
      case PM_IMAGINARY_NODE:
      case PM_STRING_NODE:
      case PM_SYMBOL_NODE:
      case PM_REGULAR_EXPRESSION_NODE:
      case PM_SOURCE_LINE_NODE:
      case PM_SOURCE_FILE_NODE:
      case PM_SOURCE_ENCODING_NODE:
        return true;
      default:
        return false;
    }
}

static void
check_literal_when(struct parser_params *p, pm_node_t *arg, const YYLTYPE *loc)
{
    /* See https://bugs.ruby-lang.org/issues/20331 for discussion about what is warned. */
    if (!arg || !p->case_labels || !p->case_labels->table) return;
    if (!nd_type_st_key_enable_p(arg)) return;

    struct case_labels *labels = p->case_labels;
    struct parse3_literal_key key = {p, arg, 0};
    if (labels->table == CHECK_LITERAL_WHEN) {
        labels->table = st_init_table(&parse3_literal_type);
    }
    else {
        st_data_t line;
        if (st_lookup(labels->table, (st_data_t)&key, &line)) {
            rb_warning2("'when' clause on line %d duplicates 'when' clause on line %d and is ignored",
                        WARN_I(parse3_node_line(p, arg)), WARN_I((int)line));
            return;
        }
    }
    struct parse3_literal_key *stored_key = PM_ARENA_ALLOC(p->prism->arena, struct parse3_literal_key);
    *stored_key = key;
    st_insert(labels->table, (st_data_t)stored_key, (st_data_t)p->ruby_sourceline);
}

/* A literal hash splat contributes its keys to the containing hash. */
static void
parse3_hash_keys(struct parser_params *p, const pm_node_t *element, pm_scratch_node_list_t *keys)
{
    if (element->type == PM_ASSOC_NODE) {
        pm_scratch_node_list_append(p->prism->arena, keys, ((const pm_assoc_node_t *)element)->key);
    }
    else if (element->type == PM_ASSOC_SPLAT_NODE) {
        const pm_node_t *value = ((const pm_assoc_splat_node_t *)element)->value;
        if (value && value->type == PM_HASH_NODE) {
            const pm_node_list_t *elements = &((const pm_hash_node_t *)value)->elements;
            for (uint32_t i = 0; i < elements->size; i++)
                parse3_hash_keys(p, elements->nodes[i], keys);
        }
    }
}

static void
warn_duplicate_keys(struct parser_params *p, const pm_node_list_t *elements)
{
    if (!elements->size) return;
    /* Keep the table on the parser so an exception from Warning.warn also
     * releases it through rb_ruby_parser_free, as in parse.y. */
    p->warn_duplicate_keys_table = st_init_table_with_size(&parse3_literal_type, elements->size);
    for (uint32_t i = 0; i < elements->size; i++) {
        pm_scratch_node_list_t keys = {0};
        parse3_hash_keys(p, elements->nodes[i], &keys);
        for (uint32_t k = 0; k < keys.size; k++) {
            struct parse3_literal_key *key = PM_ARENA_ALLOC(p->prism->arena, struct parse3_literal_key);
            *key = (struct parse3_literal_key){p, keys.nodes[k], i};
            st_data_t previous;
            if (st_lookup(p->warn_duplicate_keys_table, (st_data_t)key, &previous)) {
                const struct parse3_literal_key *old = (const void *)previous;
                /* Duplicates within a nested literal hash were already warned. */
                if (old->group != i)
                    rb_warn2L(parse3_node_line(p, old->node), "key %+"PRIsWARN" is duplicated and overwritten on line %d",
                              parse3_literal_value(p, key->node), WARN_I(parse3_node_line(p, key->node)));
            }
            st_insert(p->warn_duplicate_keys_table, (st_data_t)key, (st_data_t)key);
        }
    }
    st_free_table(p->warn_duplicate_keys_table);
    p->warn_duplicate_keys_table = NULL;
}

static pm_node_t *
new_hash(struct parser_params *p, enum p3_hash_kind kind, struct p3_sequence *elements, const YYLTYPE *location,
         const YYLTYPE *opening, const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    if (kind == P3_BARE_ASSOC_HASH) {
        pm_keyword_hash_node_t *n = NEW_PM_NODE(keyword_hash, KEYWORD_HASH, loc);
        n->elements = p3_list(q, p3_from_sequence(elements));
        warn_duplicate_keys(p, &n->elements);
        if (n->elements.size)
            n->base.location = p3_join(n->elements.nodes[0]->location,
                                       n->elements.nodes[n->elements.size - 1]->location);
        bool symbols = true;
        for (uint32_t i = 0; i < n->elements.size; i++) {
            pm_node_t *element = n->elements.nodes[i];
            if (element->type != PM_ASSOC_NODE ||
                ((pm_assoc_node_t *)element)->key->type != PM_SYMBOL_NODE) {
                symbols = false;
                break;
            }
        }
        if (symbols)
            n->base.flags |= PM_KEYWORD_HASH_NODE_FLAGS_SYMBOL_KEYS;
        return (pm_node_t *)n;
    }
    pm_hash_node_t *n = NEW_PM_NODE(hash, HASH, loc);
    n->elements = p3_list(q, p3_from_sequence(elements));
    warn_duplicate_keys(p, &n->elements);
    n->opening_loc = optional_location(opening);
    n->closing_loc = optional_location(closing);
    return (pm_node_t *)n;
}

static void
error_duplicate_pattern_variable(struct parser_params *p, ID id, const YYLTYPE *loc)
{
    if (is_private_local_id(p, id)) {
        return;
    }
    if (st_is_member(p->pvtbl, id)) {
        yyerror1(loc, "duplicated variable name");
    }
    else if (p->ctxt.in_alt_pattern && id) {
        yyerror1(loc, "variable capture in alternative pattern");
    }
    else {
        p->ctxt.capture_in_pattern = 1;
        st_insert(p->pvtbl, (st_data_t)id, 0);
    }
}

static VALUE
pattern_key_string(struct parser_params *p, pm_node_t *node)
{
    pm_symbol_node_t *symbol = (pm_symbol_node_t *)node;
    rb_encoding *encoding = node->flags & PM_SYMBOL_FLAGS_FORCED_UTF8_ENCODING ? rb_utf8_encoding() :
        node->flags & PM_SYMBOL_FLAGS_FORCED_BINARY_ENCODING ? rb_ascii8bit_encoding() : p->enc;
    return rb_enc_str_new((const char *)pm_string_source(&symbol->unescaped),
                          pm_string_length(&symbol->unescaped), encoding);
}

static void
error_duplicate_pattern_key(struct parser_params *p, ID key, const YYLTYPE *loc)
{
    if (!p->pktbl) {
        struct pattern_table *entry = PM_ARENA_ALLOC(p->prism->arena, struct pattern_table);
        entry->table = p->pktbl = st_init_numtable();
        entry->next = p->prism->pattern_key_tables;
        p->prism->pattern_key_tables = entry;
    }
    else if (st_is_member(p->pktbl, key)) {
        yyerror1(loc, "duplicated key name");
        return;
    }
    st_insert(p->pktbl, (st_data_t)key, 0);
}

/* Does the pattern node bind any (non-private) local variable? */
static int
pattern_has_capture(struct parser_params *p, pm_node_t *node)
{
    if (!node) return 0;
    switch (node->type) {
      case PM_LOCAL_VARIABLE_TARGET_NODE: {
        pm_constant_id_t id = ((pm_local_variable_target_node_t *)node)->name;
        const pm_constant_t *name = pm_parser_constant_at(p->prism->parser, pm_constant_id_index(id));
        return pm_constant_length(name) && pm_constant_start(name)[0] != '_';
      }
      case PM_CAPTURE_PATTERN_NODE:
        return pattern_has_capture(p, ((pm_capture_pattern_node_t *)node)->value) ||
               pattern_has_capture(p, (pm_node_t *)((pm_capture_pattern_node_t *)node)->target);
      case PM_PARENTHESES_NODE:
        return pattern_has_capture(p, ((pm_parentheses_node_t *)node)->body);
      case PM_ALTERNATION_PATTERN_NODE:
        return pattern_has_capture(p, ((pm_alternation_pattern_node_t *)node)->left) ||
               pattern_has_capture(p, ((pm_alternation_pattern_node_t *)node)->right);
      case PM_ARRAY_PATTERN_NODE: {
        pm_array_pattern_node_t *pattern = (pm_array_pattern_node_t *)node;
        for (uint32_t i = 0; i < pattern->requireds.size; i++)
            if (pattern_has_capture(p, pattern->requireds.nodes[i])) return 1;
        for (uint32_t i = 0; i < pattern->posts.size; i++)
            if (pattern_has_capture(p, pattern->posts.nodes[i])) return 1;
        return pattern_has_capture(p, pattern->rest);
      }
      case PM_FIND_PATTERN_NODE: {
        pm_find_pattern_node_t *pattern = (pm_find_pattern_node_t *)node;
        for (uint32_t i = 0; i < pattern->requireds.size; i++)
            if (pattern_has_capture(p, pattern->requireds.nodes[i])) return 1;
        return pattern_has_capture(p, (pm_node_t *)pattern->left) || pattern_has_capture(p, (pm_node_t *)pattern->right);
      }
      case PM_HASH_PATTERN_NODE: {
        pm_hash_pattern_node_t *pattern = (pm_hash_pattern_node_t *)node;
        for (uint32_t i = 0; i < pattern->elements.size; i++)
            if (pattern_has_capture(p, pattern->elements.nodes[i])) return 1;
        return pattern_has_capture(p, pattern->rest);
      }
      case PM_ASSOC_NODE:
        return pattern_has_capture(p, ((pm_assoc_node_t *)node)->value);
      case PM_ASSOC_SPLAT_NODE:
        return pattern_has_capture(p, ((pm_assoc_splat_node_t *)node)->value);
      case PM_SPLAT_NODE:
        return pattern_has_capture(p, ((pm_splat_node_t *)node)->expression);
      case PM_IMPLICIT_NODE:
        return pattern_has_capture(p, ((pm_implicit_node_t *)node)->value);
      default: /* values, constants, pins (`^x`, `^(expr)`) bind nothing */
        return 0;
    }
}

static pm_node_t *
new_op_assign(struct parser_params *p, pm_node_t *lhs, ID operator_value, pm_node_t *rhs, enum rb_parser_shareability shareability,
              const YYLTYPE *location, const YYLTYPE *operator_location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_node_t *target = lhs;
    if (!target)
        rb_raise(rb_eSyntaxError, "parse3.y: missing assignment target");
    bool conjunction = operator_value == tANDOP, disjunction = operator_value == tOROP;
    pm_location_t op_loc = *operator_location;
    pm_constant_id_t binary = p3_name(q, operator_value);
    pm_node_t *value = rhs;
    switch (target->type) {
      case PM_CONSTANT_TARGET_NODE: {
        pm_constant_id_t name = ((pm_constant_target_node_t *)target)->name;
        if (conjunction) {
            pm_constant_and_write_node_t *n = NEW_PM_NODE(constant_and_write, CONSTANT_AND_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        if (disjunction) {
            pm_constant_or_write_node_t *n = NEW_PM_NODE(constant_or_write, CONSTANT_OR_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        {
            pm_constant_operator_write_node_t *n =
                NEW_PM_NODE(constant_operator_write, CONSTANT_OPERATOR_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->binary_operator = binary;
            n->binary_operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
      }
      case PM_GLOBAL_VARIABLE_TARGET_NODE: {
        pm_constant_id_t name = ((pm_global_variable_target_node_t *)target)->name;
        if (conjunction) {
            pm_global_variable_and_write_node_t *n =
                NEW_PM_NODE(global_variable_and_write, GLOBAL_VARIABLE_AND_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        if (disjunction) {
            pm_global_variable_or_write_node_t *n =
                NEW_PM_NODE(global_variable_or_write, GLOBAL_VARIABLE_OR_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        {
            pm_global_variable_operator_write_node_t *n =
                NEW_PM_NODE(global_variable_operator_write, GLOBAL_VARIABLE_OPERATOR_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->binary_operator = binary;
            n->binary_operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
      }
      case PM_INSTANCE_VARIABLE_TARGET_NODE: {
        pm_constant_id_t name = ((pm_instance_variable_target_node_t *)target)->name;
        if (conjunction) {
            pm_instance_variable_and_write_node_t *n =
                NEW_PM_NODE(instance_variable_and_write, INSTANCE_VARIABLE_AND_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        if (disjunction) {
            pm_instance_variable_or_write_node_t *n =
                NEW_PM_NODE(instance_variable_or_write, INSTANCE_VARIABLE_OR_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        {
            pm_instance_variable_operator_write_node_t *n =
                NEW_PM_NODE(instance_variable_operator_write, INSTANCE_VARIABLE_OPERATOR_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->binary_operator = binary;
            n->binary_operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
      }
      case PM_LOCAL_VARIABLE_TARGET_NODE: {
        pm_constant_id_t name = ((pm_local_variable_target_node_t *)target)->name;
        const pm_constant_t *constant = pm_parser_constant_at(q->parser, pm_constant_id_index(name));
        ID id = rb_intern3((const char *)pm_constant_start(constant), pm_constant_length(constant), p->enc);
        ID *used = NULL;
        if (dyna_in_block(p)) dvar_defined_ref(p, id, &used, NULL);
        else local_id_ref(p, id, &used);
        if (used) *used |= LVAR_USED;
        if (conjunction) {
            pm_local_variable_and_write_node_t *n =
                NEW_PM_NODE(local_variable_and_write, LOCAL_VARIABLE_AND_WRITE, loc);
            n->name = name;
            n->depth = ((pm_local_variable_target_node_t *)target)->depth;
            n->name_loc = target->location;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        if (disjunction) {
            pm_local_variable_or_write_node_t *n =
                NEW_PM_NODE(local_variable_or_write, LOCAL_VARIABLE_OR_WRITE, loc);
            n->name = name;
            n->depth = ((pm_local_variable_target_node_t *)target)->depth;
            n->name_loc = target->location;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        {
            pm_local_variable_operator_write_node_t *n =
                NEW_PM_NODE(local_variable_operator_write, LOCAL_VARIABLE_OPERATOR_WRITE, loc);
            n->name = name;
            n->depth = ((pm_local_variable_target_node_t *)target)->depth;
            n->name_loc = target->location;
            n->value = value;
            n->binary_operator = binary;
            n->binary_operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
      }
      case PM_CLASS_VARIABLE_TARGET_NODE: {
        pm_constant_id_t name = ((pm_class_variable_target_node_t *)target)->name;
        if (conjunction) {
            pm_class_variable_and_write_node_t *n =
                NEW_PM_NODE(class_variable_and_write, CLASS_VARIABLE_AND_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        if (disjunction) {
            pm_class_variable_or_write_node_t *n =
                NEW_PM_NODE(class_variable_or_write, CLASS_VARIABLE_OR_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        {
            pm_class_variable_operator_write_node_t *n =
                NEW_PM_NODE(class_variable_operator_write, CLASS_VARIABLE_OPERATOR_WRITE, loc);
            n->name = name;
            n->name_loc = target->location;
            n->value = value;
            n->binary_operator = binary;
            n->binary_operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
      }
      case PM_CONSTANT_PATH_TARGET_NODE: {
        pm_constant_path_target_node_t *t = (pm_constant_path_target_node_t *)target;
        pm_constant_path_node_t *path = NEW_PM_NODE(constant_path, CONSTANT_PATH, target->location);
        path->parent = t->parent;
        path->name = t->name;
        path->name_loc = t->name_loc;
        path->delimiter_loc = t->delimiter_loc;
        if (conjunction) {
            pm_constant_path_and_write_node_t *n =
                NEW_PM_NODE(constant_path_and_write, CONSTANT_PATH_AND_WRITE, loc);
            n->target = path;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        if (disjunction) {
            pm_constant_path_or_write_node_t *n = NEW_PM_NODE(constant_path_or_write, CONSTANT_PATH_OR_WRITE, loc);
            n->target = path;
            n->value = value;
            n->operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
        {
            pm_constant_path_operator_write_node_t *n =
                NEW_PM_NODE(constant_path_operator_write, CONSTANT_PATH_OPERATOR_WRITE, loc);
            n->target = path;
            n->value = value;
            n->binary_operator = binary;
            n->binary_operator_loc = op_loc;
            return p3_shareable(p, (pm_node_t *)n, shareability);
        }
      }
      case PM_ERROR_RECOVERY_NODE:
        return target;
      default:
        rb_raise(rb_eSyntaxError, "parse3.y: invalid operator assignment");
    }
}

static pm_index_and_write_node_t *
new_index_and_write(struct parser_params *p, pm_node_t *ary, pm_arguments_node_t *args,
                    pm_node_t *rhs, const YYLTYPE *loc,
                    const YYLTYPE *opening_loc, const YYLTYPE *closing_loc, const YYLTYPE *operator_loc)
{
    struct parse3_data *q = p->prism;
    pm_index_and_write_node_t *n = NEW_PM_NODE(index_and_write, INDEX_AND_WRITE, *loc);
    n->receiver = ary;
    if (ary && ary->type == PM_SELF_NODE)
        n->base.flags |= PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY;
    n->opening_loc = *opening_loc;
    n->closing_loc = *closing_loc;
    n->arguments = args;
    n->value = rhs;
    n->operator_loc = *operator_loc;
    return n;
}

static pm_index_or_write_node_t *
new_index_or_write(struct parser_params *p, pm_node_t *ary, pm_arguments_node_t *args,
                   pm_node_t *rhs, const YYLTYPE *loc,
                   const YYLTYPE *opening_loc, const YYLTYPE *closing_loc, const YYLTYPE *operator_loc)
{
    struct parse3_data *q = p->prism;
    pm_index_or_write_node_t *n = NEW_PM_NODE(index_or_write, INDEX_OR_WRITE, *loc);
    n->receiver = ary;
    if (ary && ary->type == PM_SELF_NODE)
        n->base.flags |= PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY;
    n->opening_loc = *opening_loc;
    n->closing_loc = *closing_loc;
    n->arguments = args;
    n->value = rhs;
    n->operator_loc = *operator_loc;
    return n;
}

static pm_index_operator_write_node_t *
new_index_operator_write(struct parser_params *p, pm_node_t *ary, pm_arguments_node_t *args,
                         pm_constant_id_t binary, pm_node_t *rhs, const YYLTYPE *loc,
                         const YYLTYPE *opening_loc, const YYLTYPE *closing_loc, const YYLTYPE *operator_loc)
{
    struct parse3_data *q = p->prism;
    pm_index_operator_write_node_t *n = NEW_PM_NODE(index_operator_write, INDEX_OPERATOR_WRITE, *loc);
    n->receiver = ary;
    if (ary && ary->type == PM_SELF_NODE)
        n->base.flags |= PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY;
    n->opening_loc = *opening_loc;
    n->closing_loc = *closing_loc;
    n->arguments = args;
    n->value = rhs;
    n->binary_operator = binary;
    n->binary_operator_loc = *operator_loc;
    return n;
}

static pm_node_t *
new_ary_op_assign(struct parser_params *p, pm_node_t *ary,
                  struct p3_sequence *args, ID op, pm_node_t *rhs, const YYLTYPE *loc,
                  const YYLTYPE *opening_loc, const YYLTYPE *closing_loc, const YYLTYPE *binary_operator_loc)
{
    struct parse3_data *q = p->prism;
    pm_arguments_node_t *arguments = p3_args(q, p3_from_sequence(args));
    aryset_check(p, arguments, loc);
    pm_constant_id_t binary = p3_name(q, op);
    if (op == tANDOP) {
        return &new_index_and_write(p, ary, arguments, rhs, loc, opening_loc, closing_loc, binary_operator_loc)->base;
    }
    if (op == tOROP) {
        return &new_index_or_write(p, ary, arguments, rhs, loc, opening_loc, closing_loc, binary_operator_loc)->base;
    }
    return &new_index_operator_write(p, ary, arguments, binary, rhs, loc, opening_loc, closing_loc, binary_operator_loc)->base;
}

static pm_call_and_write_node_t *
new_call_and_write(struct parser_params *p, pm_node_t *lhs, pm_node_flags_t flags,
                   pm_constant_id_t read_name, pm_constant_id_t write_name, pm_node_t *rhs,
                   const YYLTYPE *loc, const YYLTYPE *call_operator_loc,
                   const YYLTYPE *message_loc, const YYLTYPE *operator_loc)
{
    struct parse3_data *q = p->prism;
    pm_call_and_write_node_t *n = NEW_PM_NODE(call_and_write, CALL_AND_WRITE, *loc);
    n->receiver = lhs;
    n->base.flags = flags;
    n->call_operator_loc = *call_operator_loc;
    n->message_loc = *message_loc;
    n->read_name = read_name;
    n->write_name = write_name;
    n->value = rhs;
    n->operator_loc = *operator_loc;
    return n;
}

static pm_call_or_write_node_t *
new_call_or_write(struct parser_params *p, pm_node_t *lhs, pm_node_flags_t flags,
                  pm_constant_id_t read_name, pm_constant_id_t write_name, pm_node_t *rhs,
                  const YYLTYPE *loc, const YYLTYPE *call_operator_loc,
                  const YYLTYPE *message_loc, const YYLTYPE *operator_loc)
{
    struct parse3_data *q = p->prism;
    pm_call_or_write_node_t *n = NEW_PM_NODE(call_or_write, CALL_OR_WRITE, *loc);
    n->receiver = lhs;
    n->base.flags = flags;
    n->call_operator_loc = *call_operator_loc;
    n->message_loc = *message_loc;
    n->read_name = read_name;
    n->write_name = write_name;
    n->value = rhs;
    n->operator_loc = *operator_loc;
    return n;
}

static pm_call_operator_write_node_t *
new_call_operator_write(struct parser_params *p, pm_node_t *lhs, pm_node_flags_t flags,
                        pm_constant_id_t read_name, pm_constant_id_t write_name, pm_constant_id_t binary, pm_node_t *rhs,
                        const YYLTYPE *loc, const YYLTYPE *call_operator_loc,
                        const YYLTYPE *message_loc, const YYLTYPE *operator_loc)
{
    struct parse3_data *q = p->prism;
    pm_call_operator_write_node_t *n = NEW_PM_NODE(call_operator_write, CALL_OPERATOR_WRITE, *loc);
    n->receiver = lhs;
    n->base.flags = flags;
    n->call_operator_loc = *call_operator_loc;
    n->message_loc = *message_loc;
    n->read_name = read_name;
    n->write_name = write_name;
    n->value = rhs;
    n->binary_operator = binary;
    n->binary_operator_loc = *operator_loc;
    return n;
}

static pm_node_t *
new_attr_op_assign(struct parser_params *p, pm_node_t *lhs,
                   ID atype, ID attr, ID op, pm_node_t *rhs, const YYLTYPE *loc,
                   const YYLTYPE *call_operator_loc, const YYLTYPE *message_loc, const YYLTYPE *binary_operator_loc)
{
    struct parse3_data *q = p->prism;
    pm_constant_id_t read_name = p3_name(q, attr);
    pm_node_flags_t flags = 0;
    if (lhs && lhs->type == PM_SELF_NODE)
        flags |= PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY;
    if (atype == idANDDOT)
        flags |= PM_CALL_NODE_FLAGS_SAFE_NAVIGATION;
    pm_constant_id_t binary = p3_name(q, op);
    const pm_constant_t *c = pm_parser_constant_at(q->parser, pm_constant_id_index(read_name));
    p3_value_t name = p3_text_new(q, (const char *)pm_constant_start(c), pm_constant_length(c));
    p3_text_cat(q, name, "=");
    pm_constant_id_t setter = p3_text_name(q, name);
    if (op == tANDOP) {
        return &new_call_and_write(p, lhs, flags, read_name, setter, rhs, loc, call_operator_loc, message_loc, binary_operator_loc)->base;
    }
    if (op == tOROP) {
        return &new_call_or_write(p, lhs, flags, read_name, setter, rhs, loc, call_operator_loc, message_loc, binary_operator_loc)->base;
    }
    return &new_call_operator_write(p, lhs, flags, read_name, setter, binary, rhs, loc, call_operator_loc, message_loc, binary_operator_loc)->base;
}

static pm_node_t *
const_decl(struct parser_params *p, pm_node_t *node, const YYLTYPE *location)
{
    if (p->ctxt.in_def && node->type == PM_CONSTANT_PATH_TARGET_NODE) {
#ifndef RIPPER
        yyerror1(location, "dynamic constant assignment");
#else
        set_value(assign_error(p, "dynamic constant assignment", p->s_lvalue));
#endif
    }
    return node;
}


#ifdef RIPPER
static VALUE
assign_error(struct parser_params *p, const char *mesg, VALUE a)
{
    a = dispatch2(assign_error, ERR_MESG(), a);
    ripper_error(p);
    return a;
}
#endif


static pm_node_t *
new_bodystmt(struct parser_params *p, pm_node_t *body, pm_node_t *rescue_value, pm_node_t *otherwise_value,
             pm_node_t *ensure, const YYLTYPE *location, const YYLTYPE *else_keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    if (!rescue_value && !ensure)
        return body;
    struct parse3_begin *begin = (struct parse3_begin *)p3_alloc(q, PM_BEGIN_NODE, sizeof(*begin), loc);
    pm_begin_node_t *n = &begin->node;
    if (ensure) {
        begin->statement_location = location_span(loc.start, ((struct parse3_ensure *)ensure)->end_offset);
    }
    else {
        pm_location_t head = ((struct parse3_statements *)body)->statement_location;
        uint32_t end = otherwise_value ?
            PM_LOCATION_END(&((struct parse3_statements *)otherwise_value)->statement_location) :
            ((struct parse3_rescue *)rescue_value)->end_offset;
        begin->statement_location = location_span(head.start, end);
    }
    n->statements = p3_statements(q, p3_from_node(body));
    n->rescue_clause = (pm_rescue_node_t *)rescue_value;
    n->ensure_clause = (pm_ensure_node_t *)ensure;
    if (rescue_value && otherwise_value) {
        pm_else_node_t *otherwise = NEW_PM_NODE(else, ELSE, node_location(otherwise_value));
        otherwise->statements = p3_statements(q, p3_from_node(otherwise_value));
        otherwise->else_keyword_loc = optional_location(else_keyword);
        otherwise->base.location = p3_join(otherwise->else_keyword_loc, otherwise->base.location);
        n->else_clause = otherwise;
    }
    return (pm_node_t *)n;
}

static void
warn_unused_var(struct parser_params *p, struct local_vars *local)
{
    int cnt;

    if (!local->used) return;
    cnt = local->used->pos;
    if (cnt != local->vars->pos) {
        parse3_fatal(p, "local->used->pos != local->vars->pos");
    }
#ifndef RIPPER
    ID *v = local->vars->tbl;
    ID *u = local->used->tbl;
    for (int i = 0; i < cnt; ++i) {
        if (!v[i] || (u[i] & LVAR_USED)) continue;
        if (is_private_local_id(p, v[i])) continue;
        rb_warn1L((int)u[i], "assigned but unused variable - %"PRIsWARN, rb_id2str(v[i]));
    }
#endif
}

static void
local_push(struct parser_params *p, int toplevel_scope)
{
    struct local_vars *local;
    int inherits_dvars = toplevel_scope && compile_for_eval;
    int warn_unused_vars = RTEST(ruby_verbose);
#ifndef RIPPER
    if (toplevel_scope && (compile_for_eval || e_option_supplied(p) ||
                          (p->prism->options && p->prism->options->scopes_count))) warn_unused_vars = 0;
#endif

    local = ALLOC(struct local_vars);
    local->numparam.outer = 0;
    local->numparam.inner = 0;
    local->numparam.current = 0;
    local->it = 0;
    local->prev = p->lvtbl;
    local->args = vtable_alloc(0);
    local->vars = vtable_alloc(inherits_dvars ? DVARS_INHERIT : DVARS_TOPSCOPE);
    local->used = warn_unused_vars ? vtable_alloc(0) : 0;

# if WARN_PAST_SCOPE
    local->past = 0;
# endif
    CMDARG_PUSH(0);
    COND_PUSH(0);
    p->lvtbl = local;
}

static void
vtable_chain_free(struct parser_params *p, struct vtable *table)
{
    while (!DVARS_TERMINAL_P(table)) {
        struct vtable *cur_table = table;
        table = cur_table->prev;
        vtable_free(cur_table);
    }
}

static void
local_free(struct parser_params *p, struct local_vars *local)
{
    vtable_chain_free(p, local->used);

# if WARN_PAST_SCOPE
    vtable_chain_free(p, local->past);
# endif

    vtable_chain_free(p, local->args);
    vtable_chain_free(p, local->vars);

    ruby_xfree_sized(local, sizeof(struct local_vars));
}

static void
local_pop(struct parser_params *p)
{
    struct local_vars *local = p->lvtbl->prev;
    if (p->lvtbl->used) {
        warn_unused_var(p, p->lvtbl);
    }

    local_free(p, p->lvtbl);
    p->lvtbl = local;

    CMDARG_POP();
    COND_POP();
}

static bool
numparam_name(struct parser_params *p, ID id)
{
    if (!NUMPARAM_ID_P(id)) return false;
    compile_error(p, "_%d is reserved for numbered parameter",
        NUMPARAM_ID_TO_IDX(id));
    return true;
}

static void
arg_var(struct parser_params *p, ID id)
{
    numparam_name(p, id);
    vtable_add(p->lvtbl->args, id);
}

static void
local_var(struct parser_params *p, ID id)
{
    numparam_name(p, id);
    vtable_add(p->lvtbl->vars, id);
    if (p->lvtbl->used) {
        vtable_add(p->lvtbl->used, (ID)p->ruby_sourceline);
    }
}


static int
local_id_ref(struct parser_params *p, ID id, ID **vidrefp)
{
    struct vtable *vars, *args, *used;

    vars = p->lvtbl->vars;
    args = p->lvtbl->args;
    used = p->lvtbl->used;

    while (vars && !DVARS_TERMINAL_P(vars->prev)) {
        vars = vars->prev;
        args = args->prev;
        if (used) used = used->prev;
    }

    if (vars && vars->prev == DVARS_INHERIT) {
        return rb_parser_local_defined(p, id, p->parent_iseq);
    }
    else if (vtable_included(args, id)) {
        return 1;
    }
    else {
        int i = vtable_included(vars, id);
        if (i && used && vidrefp) *vidrefp = &used->tbl[i-1];
        return i != 0;
    }
}

static int
local_id_in_options(struct parser_params *p, ID id, uint32_t *depth)
{
    /* Numbered parameters belong to their block, including across eval. */
    if (NUMPARAM_ID_P(id)) return 0;
    if (!p->lvtbl->prev && p->prism && p->prism->options) {
        const pm_options_t *options = p->prism->options;
        const char *name = rb_id2name(id);
        if (!name) return 0;
        size_t length = strlen(name);
        for (size_t level = 1; level < options->scopes_count; level++) {
            const pm_options_scope_t *scope = &options->scopes[options->scopes_count - 1 - level];
            for (size_t j = 0; j < scope->locals_count; j++) {
                if (pm_string_length(&scope->locals[j]) == length &&
                    memcmp(pm_string_source(&scope->locals[j]), name, length) == 0) {
                    if (depth) *depth += (uint32_t)level;
                    return 1;
                }
            }
        }
    }
    return 0;
}

static int
local_id(struct parser_params *p, ID id)
{
    return local_id_ref(p, id, NULL) || local_id_in_options(p, id, NULL);
}

static int
check_forwarding_args(struct parser_params *p)
{
    if (local_id(p, idFWD_ALL)) return TRUE;
    const pm_options_t *options = p->prism->options;
    if (!p->lvtbl->prev && options) {
        for (size_t i = 0; i + 1 < options->scopes_count; i++)
            if (options->scopes[i].forwarding & PM_OPTIONS_SCOPE_FORWARDING_ALL) return TRUE;
    }
    compile_error(p, "unexpected ...");
    return FALSE;
}

static void
add_forwarding_args(struct parser_params *p)
{
    arg_var(p, idFWD_REST);
    arg_var(p, idFWD_KWREST);
    arg_var(p, idFWD_BLOCK);
    arg_var(p, idFWD_ALL);
}

static void
forwarding_arg_check(struct parser_params *p, ID arg, ID all, const char *var)
{
    bool conflict = false;

    struct vtable *vars, *args;

    vars = p->lvtbl->vars;
    args = p->lvtbl->args;

    while (vars && !DVARS_TERMINAL_P(vars->prev)) {
        conflict |= (vtable_included(args, arg) && !(all && vtable_included(args, all)));
        vars = vars->prev;
        args = args->prev;
    }

    bool found = false;
    if (vars && vars->prev == DVARS_INHERIT && !found) {
        found = (rb_parser_local_defined(p, arg, p->parent_iseq) &&
                 !(all && rb_parser_local_defined(p, all, p->parent_iseq)));
    }
    else {
        found = (vtable_included(args, arg) &&
                 !(all && vtable_included(args, all)));
    }

    if (!found && !p->lvtbl->prev && p->prism->options) {
        const pm_options_t *options = p->prism->options;
        uint8_t flag = arg == idFWD_REST ? PM_OPTIONS_SCOPE_FORWARDING_POSITIONALS :
                       arg == idFWD_KWREST ? PM_OPTIONS_SCOPE_FORWARDING_KEYWORDS :
                       PM_OPTIONS_SCOPE_FORWARDING_BLOCK;
        for (size_t i = 0; i + 1 < options->scopes_count; i++) {
            if (options->scopes[i].forwarding & flag) found = true;
        }
    }
    if (!found) {
        compile_error(p, "no anonymous %s parameter", var);
    }
    else if (conflict) {
        compile_error(p, "anonymous %s parameter is also used within block", var);
    }
}

static struct numparam_save
numparam_push(struct parser_params *p)
{
    struct local_vars *local = p->lvtbl;
    struct numparam_save save = {local->numparam.inner, local->it};
    if (!local->numparam.outer) {
        local->numparam.outer = local->numparam.current;
    }
    local->numparam.inner = 0;
    local->numparam.current = 0;
    local->it = 0;
    return save;
}

static void
numparam_pop(struct parser_params *p, const struct numparam_save *save)
{
    struct local_vars *local = p->lvtbl;
    if (save->inner) {
        /* prefer first one */
        local->numparam.inner = save->inner;
    }
    else if (local->numparam.current) {
        /* current and inner are exclusive */
        local->numparam.inner = local->numparam.current;
    }
    if (p->max_numparam > NO_PARAM) {
        /* current and outer are exclusive */
        local->numparam.current = local->numparam.outer;
        local->numparam.outer = 0;
    }
    else {
        /* no numbered parameter */
        local->numparam.current = 0;
    }
    local->it = save->it;
}

static const struct vtable *
dyna_push(struct parser_params *p)
{
    p->lvtbl->args = vtable_alloc(p->lvtbl->args);
    p->lvtbl->vars = vtable_alloc(p->lvtbl->vars);
    if (p->lvtbl->used) {
        p->lvtbl->used = vtable_alloc(p->lvtbl->used);
    }
    return p->lvtbl->args;
}

static void
dyna_pop_vtable(struct parser_params *p, struct vtable **vtblp)
{
    struct vtable *tmp = *vtblp;
    *vtblp = tmp->prev;
# if WARN_PAST_SCOPE
    if (p->past_scope_enabled) {
        tmp->prev = p->lvtbl->past;
        p->lvtbl->past = tmp;
        return;
    }
# endif
    vtable_free(tmp);
}

static void
dyna_pop_1(struct parser_params *p)
{
    struct vtable *tmp;

    if ((tmp = p->lvtbl->used) != 0) {
        warn_unused_var(p, p->lvtbl);
        p->lvtbl->used = p->lvtbl->used->prev;
        vtable_free(tmp);
    }
    dyna_pop_vtable(p, &p->lvtbl->args);
    dyna_pop_vtable(p, &p->lvtbl->vars);
}

static void
dyna_pop(struct parser_params *p, const struct vtable *lvargs)
{
    while (p->lvtbl->args != lvargs) {
        dyna_pop_1(p);
        if (!p->lvtbl->args) {
            struct local_vars *local = p->lvtbl->prev;
            ruby_xfree_sized(p->lvtbl, sizeof(*p->lvtbl));
            p->lvtbl = local;
        }
    }
    dyna_pop_1(p);
}

static int
dyna_in_block(struct parser_params *p)
{
    return !DVARS_TERMINAL_P(p->lvtbl->vars) && p->lvtbl->vars->prev != DVARS_TOPSCOPE;
}


static int
dvar_defined_ref(struct parser_params *p, ID id, ID **vidrefp, uint32_t *depth)
{
    struct vtable *vars, *args, *used;
    int i;

    args = p->lvtbl->args;
    vars = p->lvtbl->vars;
    used = p->lvtbl->used;

    while (!DVARS_TERMINAL_P(vars)) {
        if (vtable_included(args, id)) {
            return 1;
        }
        if ((i = vtable_included(vars, id)) != 0) {
            if (used && vidrefp) *vidrefp = &used->tbl[i-1];
            return 1;
        }
        /* On a miss, leave the depth at the outermost parser scope. */
        if (depth && !DVARS_TERMINAL_P(vars->prev)) (*depth)++;
        args = args->prev;
        vars = vars->prev;
        if (!vidrefp) used = 0;
        if (used) used = used->prev;
    }

    if (vars == DVARS_INHERIT && !NUMPARAM_ID_P(id)) {
        return rb_dvar_defined(id, p->parent_iseq);
    }

    return 0;
}

static int
dvar_defined(struct parser_params *p, ID id)
{
    return dvar_defined_ref(p, id, NULL, NULL);
}

static int
dvar_curr(struct parser_params *p, ID id)
{
    return (vtable_included(p->lvtbl->args, id) ||
            vtable_included(p->lvtbl->vars, id));
}

static void reg_fragment_enc_error(struct parser_params* p, rb_parser_string_t *str, int c);
static void
reg_fragment_enc_error(struct parser_params* p, rb_parser_string_t *str, int c)
{
    compile_error(p,
        "regexp encoding option '%c' differs from source encoding '%s'",
        c, rb_enc_name(rb_parser_str_get_encoding(str)));
}


static void
reg_fragment_setenc(struct parser_params* p, rb_parser_string_t *str, int options)
{
    int c = rb_reg_fragment_setenc(p, str, options);
    if (c) reg_fragment_enc_error(p, str, c);
}


static void
parser_initialize(struct parser_params *p)
{
    /* note: we rely on TypedData_Make_Struct to set most fields to 0 */
    p->command_start = TRUE;
    p->ruby_sourcefile_string = Qnil;
    p->lex.lpar_beg = -1; /* make lambda_beginning_p() == FALSE at first */
    string_buffer_init(p);
    p->delayed.token = NULL;
    p->frozen_string_literal = -1; /* not specified */
    rb_source_hash_init(&p->source_hash);
#ifndef RIPPER
    /* Native parse data is set up by rb_parse3_parse and parse3_parse_body. */
#else
    p->result = Qnil;
    p->parsing_thread = Qnil;
    p->s_value = Qnil;
    p->s_lvalue = Qnil;
    p->s_value_stack = rb_ary_new();
#endif
    p->debug_buffer = Qnil;
    p->debug_output = rb_ractor_stdout();
    p->enc = rb_utf8_encoding();
    p->exits = 0;
}


void
rb_ruby_parser_mark(void *ptr)
{
    struct parser_params *p = (struct parser_params*)ptr;

    rb_gc_mark(p->ruby_sourcefile_string);
#ifndef RIPPER
    /* Native parse data is marked by p3_mark. */
#else
    rb_gc_mark(p->value);
    rb_gc_mark(p->result);
    rb_gc_mark(p->parsing_thread);
    rb_gc_mark(p->s_value);
    rb_gc_mark(p->s_lvalue);
    rb_gc_mark(p->s_value_stack);
    if (p->prism) {
        rb_gc_mark(p->prism->source);
        rb_gc_mark(p->prism->path);
    }
#endif
    rb_gc_mark(p->debug_buffer);
    rb_gc_mark(p->debug_output);
}

#ifdef RIPPER
static VALUE
parse3_ripper_free_ast(VALUE pointer)
{
    struct parser_params *p = (struct parser_params *)pointer;
    struct parse3_data *q = p->prism;
    if (q) {
        if (p->warn_duplicate_keys_table) {
            st_free_table(p->warn_duplicate_keys_table);
            p->warn_duplicate_keys_table = NULL;
        }
        for (struct pattern_table *entry = q->pattern_tables; entry; entry = entry->next)
            st_free_table(entry->table);
        p->pvtbl = NULL;
        for (struct pattern_table *entry = q->pattern_key_tables; entry; entry = entry->next)
            st_free_table(entry->table);
        p->pktbl = NULL;
        clear_case_labels(p);
        p->exits = 0;
        pm_parser_free(q->parser);
        pm_arena_free(q->arena);
        pm_options_free((pm_options_t *)q->options);
        xfree(q);
        p->prism = NULL;
    }
    return Qnil;
}
#endif

void
rb_ruby_parser_free(void *ptr)
{
    struct parser_params *p = (struct parser_params*)ptr;
    struct local_vars *local, *prev;

    if (p->warn_duplicate_keys_table) {
        st_free_table(p->warn_duplicate_keys_table);
        p->warn_duplicate_keys_table = NULL;
    }

    if (p->tokenbuf) {
        ruby_xfree_sized(p->tokenbuf, p->toksiz);
    }

    for (local = p->lvtbl; local; local = prev) {
        prev = local->prev;
        local_free(p, local);
    }

    {
        token_info *ptinfo;
        while ((ptinfo = p->token_info) != 0) {
            p->token_info = ptinfo->next;
            xfree(ptinfo);
        }
    }
    string_buffer_free(p);
    if (p->delayed.token) rb_parser_string_free(p, p->delayed.token);

#ifndef RIPPER
    if (p->prism) {
        for (struct pattern_table *entry = p->prism->pattern_tables; entry; entry = entry->next)
            st_free_table(entry->table);
        for (struct pattern_table *entry = p->prism->pattern_key_tables; entry; entry = entry->next)
            st_free_table(entry->table);
    }
    clear_case_labels(p);
#endif

    while (p->strterms) {
        struct strterm_entry *entry = p->strterms;
        p->strterms = entry->next;
        xfree(entry);
    }
    p->lex.strterm = 0;

#ifdef RIPPER
    parse3_ripper_free_ast((VALUE)p);
#endif
    xfree(ptr);
}

size_t
rb_ruby_parser_memsize(const void *ptr)
{
    struct parser_params *p = (struct parser_params*)ptr;
    struct local_vars *local;
    size_t size = sizeof(*p);

    size += p->toksiz;
    for (local = p->lvtbl; local; local = local->prev) {
        size += sizeof(*local);
        if (local->vars) size += local->vars->capa * sizeof(ID);
    }
    return size;
}


#ifdef RIPPER
rb_encoding *
rb_ruby_parser_encoding(rb_parser_t *p)
{
    return p->enc;
}

int
rb_ruby_parser_end_seen_p(rb_parser_t *p)
{
    return p->ruby__end__seen;
}

int
rb_ruby_parser_set_yydebug(rb_parser_t *p, int flag)
{
    return p->debug = flag;
}

int
rb_ruby_parser_get_yydebug(rb_parser_t *p)
{
    return p->debug;
}

void
rb_ruby_parser_set_value(rb_parser_t *p, VALUE value)
{
    p->value = value;
}

int
rb_ruby_parser_error_p(rb_parser_t *p)
{
    return p->error_p;
}

VALUE
rb_ruby_parser_debug_output(rb_parser_t *p)
{
    return p->debug_output;
}

void
rb_ruby_parser_set_debug_output(rb_parser_t *p, VALUE output)
{
    p->debug_output = output;
}

VALUE
rb_ruby_parser_parsing_thread(rb_parser_t *p)
{
    return p->parsing_thread;
}

void
rb_ruby_parser_set_parsing_thread(rb_parser_t *p, VALUE parsing_thread)
{
    p->parsing_thread = parsing_thread;
}

void
rb_ruby_parser_ripper_initialize(rb_parser_t *p, rb_parser_lex_gets_func *gets, rb_parser_input_data input, VALUE sourcefile_string, const char *sourcefile, int sourceline)
{
    p->lex.gets = gets;
    p->lex.input = input;
    p->eofp = 0;
    p->ruby_sourcefile_string = sourcefile_string;
    p->ruby_sourcefile = sourcefile;
    p->ruby_sourceline = sourceline;
}

VALUE
rb_ruby_parser_result(rb_parser_t *p)
{
    return p->result;
}

rb_encoding *
rb_ruby_parser_enc(rb_parser_t *p)
{
    return p->enc;
}

VALUE
rb_ruby_parser_ruby_sourcefile_string(rb_parser_t *p)
{
    return p->ruby_sourcefile_string;
}

int
rb_ruby_parser_ruby_sourceline(rb_parser_t *p)
{
    return p->ruby_sourceline;
}

int
rb_ruby_parser_lex_state(rb_parser_t *p)
{
    return p->lex.state;
}

static VALUE
parse3_ripper_parse_body(VALUE pointer)
{
    struct parser_params *p = (struct parser_params *)pointer;
    parser_prepare(p);
    ripper_yyparse((void *)p);
    return Qnil;
}

void
rb_ruby_ripper_parse0(rb_parser_t *p)
{
    struct parse3_data *q = p->prism = ruby_xcalloc(1, sizeof(*q));
    q->source = rb_str_new(0, 0);
    q->ruby_parser = p;
    q->path = p->ruby_sourcefile_string;
    q->string_segment_start = UINT32_MAX;
    q->arena = pm_arena_new();
    pm_options_t *options = pm_options_new();
    pm_options_line_set(options, p->ruby_sourceline + 1);
    q->options = options;
    q->parser = pm_parser_new(q->arena, (const uint8_t *)RSTRING_PTR(q->source), 0, options);
    q->parser->stack_base = (uintptr_t)&q;
    rb_ensure(parse3_ripper_parse_body, (VALUE)p, parse3_ripper_free_ast, (VALUE)p);
}

int
rb_ruby_ripper_dedent_string(rb_parser_t *p, rb_parser_string_t *string, int width)
{
    return dedent_string(p, string, width);
}

int
rb_ruby_ripper_initialized_p(rb_parser_t *p)
{
    return p->lex.input != 0;
}

void
rb_ruby_ripper_parser_initialize(rb_parser_t *p)
{
    parser_initialize(p);
}

long
rb_ruby_ripper_column(rb_parser_t *p)
{
    return p->lex.ptok - p->lex.pbeg;
}

long
rb_ruby_ripper_token_len(rb_parser_t *p)
{
    return p->lex.pcur - p->lex.ptok;
}

rb_parser_string_t *
rb_ruby_ripper_lex_lastline(rb_parser_t *p)
{
    return p->lex.lastline;
}

VALUE
rb_ruby_ripper_lex_state_name(struct parser_params *p, int state)
{
    return parse3_lex_state_name(p, (enum lex_state_e)state);
}


struct parser_params*
rb_ruby_ripper_parser_allocate(void)
{
    return (struct parser_params *)ruby_xcalloc(1, sizeof(struct parser_params));
}
#endif /* RIPPER */


#ifdef RIPPER
#define validate(x) (void)(x)

static VALUE
ripper_dispatch0(struct parser_params *p, ID mid)
{
    return rb_funcall(p->value, mid, 0);
}

static VALUE
ripper_dispatch1(struct parser_params *p, ID mid, VALUE a)
{
    validate(a);
    return rb_funcall(p->value, mid, 1, a);
}

static VALUE
ripper_dispatch2(struct parser_params *p, ID mid, VALUE a, VALUE b)
{
    validate(a);
    validate(b);
    return rb_funcall(p->value, mid, 2, a, b);
}

static VALUE
ripper_dispatch3(struct parser_params *p, ID mid, VALUE a, VALUE b, VALUE c)
{
    validate(a);
    validate(b);
    validate(c);
    return rb_funcall(p->value, mid, 3, a, b, c);
}

static VALUE
ripper_dispatch4(struct parser_params *p, ID mid, VALUE a, VALUE b, VALUE c, VALUE d)
{
    validate(a);
    validate(b);
    validate(c);
    validate(d);
    return rb_funcall(p->value, mid, 4, a, b, c, d);
}

static VALUE
ripper_dispatch5(struct parser_params *p, ID mid, VALUE a, VALUE b, VALUE c, VALUE d, VALUE e)
{
    validate(a);
    validate(b);
    validate(c);
    validate(d);
    validate(e);
    return rb_funcall(p->value, mid, 5, a, b, c, d, e);
}

static VALUE
ripper_dispatch7(struct parser_params *p, ID mid, VALUE a, VALUE b, VALUE c, VALUE d, VALUE e, VALUE f, VALUE g)
{
    validate(a);
    validate(b);
    validate(c);
    validate(d);
    validate(e);
    validate(f);
    validate(g);
    return rb_funcall(p->value, mid, 7, a, b, c, d, e, f, g);
}

void
ripper_error(struct parser_params *p)
{
    p->error_p = TRUE;
}

VALUE
ripper_value(struct parser_params *p)
{
    (void)yystpcpy; /* may not used in newer bison */

    return p->value;
}

#endif /* RIPPER */
/*
 * Local variables:
 * mode: c
 * c-file-style: "ruby"
 * End:
 */


#define MAX(a, b) ((a) > (b) ? (a) : (b))
#define MIN(a, b) ((a) < (b) ? (a) : (b))
static inline const char *p3_text_ptr(p3_value_t v) {
    return v.token->bytes;
}

static inline long p3_text_size(p3_value_t v) {
    return v.token->length;
}

static void
p3_print_semantic(struct parser_params *p, p3_value_t value)
{
    switch (value.kind) {
      case P3_ABSENT:
        break;
      case P3_NODE:
        parse3_printf(p, "%s", pm_node_type(value.node->type));
        break;
      case P3_TEXT:
        parse3_printf(p, "%.*s", (int)value.token->length, value.token->bytes);
        break;
      case P3_SEQUENCE:
        parse3_printf(p, "list(%ld)", p3_sequence_size(value));
        break;
      default:
        parse3_printf(p, "syntax value %d", (int)value.kind);
        break;
    }
}

static p3_value_t
p3_token_at(struct parse3_data *q, long index)
{
    RUBY_ASSERT(index >= 0 && (size_t)index < q->tokens.size);
    return p3_from_token(q->tokens.values[index]);
}

static void
p3_token_append(struct parse3_data *q, struct p3_token *token)
{
    struct p3_token_list *list = &q->tokens;
    if (list->size == list->capacity) {
        uint32_t capacity = list->capacity ? list->capacity * 2 : 64;
        if (capacity < list->capacity) rb_raise(rb_eArgError, "parse3.y: too many tokens");
        struct p3_token **values = PM_ARENA_ALLOC_ARRAY(q->arena, struct p3_token *, capacity);
        if (list->size) memcpy(values, list->values, list->size * sizeof(*values));
        list->values = values;
        list->capacity = capacity;
    }
    if (list->size && token->location.start < list->values[list->size - 1]->location.start)
        list->unordered = true;
    list->values[list->size++] = token;
}

/* Heredocs can emit tokens out of source order. Keep their lexical order;
 * ordinary input can use binary search to avoid rescanning the entire file. */
static uint32_t
p3_token_start(const struct parse3_data *q, uint32_t offset)
{
    if (q->tokens.unordered) return 0;
    uint32_t left = 0, right = q->tokens.size;
    while (left < right) {
        uint32_t middle = left + (right - left) / 2;
        if (q->tokens.values[middle]->location.start < offset)
            left = middle + 1;
        else
            right = middle;
    }
    return left;
}

static void
p3_segment_append(struct parse3_data *q, uint32_t start, uint32_t end, uint32_t cooked_end)
{
    struct p3_segment_list *list = &q->string_segments;
    if (list->size == list->capacity) {
        uint32_t capacity = list->capacity ? list->capacity * 2 : 8;
        if (capacity < list->capacity) rb_raise(rb_eArgError, "parse3.y: too many string segments");
        struct p3_string_segment *values = PM_ARENA_ALLOC_ARRAY(q->arena, struct p3_string_segment, capacity);
        if (list->size) memcpy(values, list->values, list->size * sizeof(*values));
        list->values = values;
        list->capacity = capacity;
    }
    list->values[list->size++] = (struct p3_string_segment){start, end, cooked_end};
}

static p3_value_t
p3_values(struct parser_params *p, size_t count, ...)
{
    struct p3_sequence *sequence = PM_ARENA_ZALLOC(p->prism->arena, struct p3_sequence);
    sequence->nodes_only = true;
    p3_value_t result = {.kind = P3_SEQUENCE, .sequence = sequence};
    va_list args;
    va_start(args, count);
    for (size_t i = 0; i < count; i++) p3_sequence_push(p, result, va_arg(args, p3_value_t));
    va_end(args);
    return result;
}

static p3_value_t
p3_sequence_push(struct parser_params *p, p3_value_t value, p3_value_t item)
{
    struct p3_sequence *list = value.sequence;
    list->trailing_comma = (pm_location_t){0};
    if (list->nodes_only) {
        if (item.kind == P3_NODE) {
            pm_scratch_node_list_append(p->prism->arena, &list->nodes, item.node);
            list->finalized = (pm_node_list_t){0};
            return value;
        }
        list->size = list->nodes.size;
        list->capacity = list->size;
        list->values = PM_ARENA_ALLOC_ARRAY(p->prism->arena, p3_value_t, list->size);
        for (uint32_t i = 0; i < list->size; i++) list->values[i] = p3_from_node(list->nodes.nodes[i]);
        list->nodes_only = false;
    }
    if (list->size == list->capacity) {
        uint32_t capacity = list->capacity ? list->capacity * 2 : 4;
        if (capacity < list->capacity) rb_raise(rb_eArgError, "parse3.y: list too large");
        p3_value_t *values = PM_ARENA_ALLOC_ARRAY(p->prism->arena, p3_value_t, capacity);
        if (list->size) memcpy(values, list->values, list->size * sizeof(*values));
        list->values = values;
        list->capacity = capacity;
    }
    list->values[list->size++] = item;
    return value;
}

static p3_value_t
p3_sequence_unshift(struct parser_params *p, p3_value_t list, p3_value_t item)
{
    pm_location_t trailing_comma = list.sequence->trailing_comma;
    p3_sequence_push(p, list, P3_NONE);
    memmove(list.sequence->values + 1, list.sequence->values, (list.sequence->size - 1) * sizeof(item));
    list.sequence->values[0] = item;
    list.sequence->trailing_comma = trailing_comma;
    return list;
}

static p3_value_t
p3_sequence_concat(struct parser_params *p, p3_value_t list, p3_value_t other)
{
    size_t count = p3_sequence_size(other);
    for (size_t i = 0; i < count; i++) p3_sequence_push(p, list, p3_sequence_at(other, i));
    return list;
}

static p3_value_t
p3_sequence_dup(struct parser_params *p, p3_value_t value)
{
    p3_value_t copy = p3_values(p, 0);
    copy.sequence->nodes_only = value.sequence->nodes_only;
    p3_sequence_concat(p, copy, value);
    copy.sequence->opening = value.sequence->opening;
    copy.sequence->closing = value.sequence->closing;
    copy.sequence->trailing_comma = value.sequence->trailing_comma;
    return copy;
}

static p3_value_t
p3_text_new(struct parse3_data *q, const char *bytes, size_t length)
{
    struct p3_token *token = PM_ARENA_ZALLOC(q->arena, struct p3_token);
    char *copy = pm_arena_alloc(q->arena, length + 1, 1);
    memcpy(copy, bytes, length);
    copy[length] = 0;
    token->bytes = copy;
    token->length = length;
    token->location.length = (uint32_t)length;
    token->encoding = rb_utf8_encoding();
    token->kind = tIDENTIFIER;
    return (p3_value_t){.kind = P3_TEXT, .token = token};
}

static p3_value_t
p3_text_encoded(struct parse3_data *q, const char *bytes, size_t length, rb_encoding *encoding)
{
    p3_value_t result = p3_text_new(q, bytes, length);
    result.token->encoding = encoding;
    return result;
}

static p3_value_t
p3_text_dup(struct parse3_data *q, p3_value_t value)
{
    p3_value_t copy = p3_text_new(q, p3_text_ptr(value), p3_text_size(value));
    if (value.kind == P3_TEXT) {
        copy.token->location = value.token->location;
        copy.token->kind = value.token->kind;
        copy.token->encoding = value.token->encoding;
    }
    return copy;
}

static void
p3_text_resize(p3_value_t value, size_t length)
{
    RUBY_ASSERT(length <= value.token->length);
    value.token->length = length;
    ((char *)value.token->bytes)[length] = 0;
}

static void
p3_text_cat(struct parse3_data *q, p3_value_t value, const char *suffix)
{
    size_t added = strlen(suffix), length = value.token->length;
    char *bytes = pm_arena_alloc(q->arena, length + added + 1, 1);
    memcpy(bytes, value.token->bytes, length);
    memcpy(bytes + length, suffix, added + 1);
    value.token->bytes = bytes;
    value.token->length += added;
}

static ID
p3_text_intern(p3_value_t value)
{
    return rb_intern3(value.token->bytes, value.token->length, (rb_encoding *)value.token->encoding);
}

static p3_value_t
p3_text_without_underscores(struct parse3_data *q, const char *source, size_t size)
{
    p3_value_t result = p3_text_new(q, source, size);
    char *bytes = (char *)result.token->bytes;
    size_t length = 0;
    for (size_t i = 0; i < result.token->length; i++) if (bytes[i] != '_') bytes[length++] = bytes[i];
    p3_text_resize(result, length);
    return result;
}

static rb_code_position_t
source_position(struct parser_params *p, uint32_t offset)
{
    struct parse3_data *q = p->prism;
    int first_line = pm_parser_start_line(q->parser);
    pm_line_column_t pos = pm_line_offset_list_line_column(pm_parser_line_offsets(q->parser), offset, first_line);
    if (pos.line == first_line && RSTRING_LEN(q->source) >= 3 &&
        memcmp(RSTRING_PTR(q->source), "\xef\xbb\xbf", 3) == 0) {
        pos.column = pos.column >= 3 ? pos.column - 3 : 0;
    }
    return (rb_code_position_t){pos.line, parser_column(pos.column)};
}

static void
print_location(struct parser_params *p, pm_location_t loc)
{
    rb_code_position_t beg = source_position(p, loc.start);
    rb_code_position_t end = loc.length ? source_position(p, PM_LOCATION_END(&loc)) : beg;
    parse3_printf(p, "%d.%d-%d.%d", beg.lineno, beg.column, end.lineno, end.column);
}

static pm_node_t *
p3_alloc(struct parse3_data *q, pm_node_type_t type, size_t size, pm_location_t loc)
{
    pm_node_t *node = pm_arena_zalloc(q->arena, size, PRISM_ALIGNOF(void *));
    node->type = type;
    node->node_id = ++q->parser->node_id;
    node->location = loc;
    switch (type) {
      case PM_NIL_NODE: case PM_TRUE_NODE: case PM_FALSE_NODE:
      case PM_INTEGER_NODE: case PM_FLOAT_NODE: case PM_RATIONAL_NODE: case PM_IMAGINARY_NODE:
      case PM_SYMBOL_NODE: case PM_REGULAR_EXPRESSION_NODE:
      case PM_SOURCE_ENCODING_NODE: case PM_SOURCE_LINE_NODE:
        node->flags |= PM_NODE_FLAG_STATIC_LITERAL;
        break;
      default:
        break;
    }
    return node;
}
#define P3_WRAP(node) p3_from_node((pm_node_t *)node)

static pm_node_t *
p3_node(p3_value_t value)
{
    return value.kind == P3_NODE ? value.node : NULL;
}

static pm_location_t
node_location(const pm_node_t *node)
{
    return node ? node->location : (pm_location_t){0};
}

static pm_location_t
p3_vloc(p3_value_t value)
{
    if (value.kind == P3_NODE) return value.node->location;
    if (value.kind == P3_TEXT) return value.token->location;
    if (value.kind == P3_SEQUENCE && p3_sequence_size(value)) {
        pm_location_t first = p3_vloc(p3_sequence_at(value, 0));
        pm_location_t last = p3_vloc(p3_sequence_at(value, -1));
        uint32_t start = MIN(first.start, last.start);
        return (pm_location_t){start, MAX(first.start + first.length, last.start + last.length) - start};
    }
    return (pm_location_t){0};
}

static pm_location_t
p3_join(pm_location_t left, pm_location_t right)
{
    if (!left.length)
        return right;
    if (!right.length)
        return left;
    uint32_t start = MIN(left.start, right.start);
    return (pm_location_t){start, MAX(left.start + left.length, right.start + right.length) - start};
}


/* Convert a lexer ID only when constructing a Prism node. */
static pm_constant_id_t
p3_name(struct parse3_data *q, ID id)
{
    if (!id) return 0;
    const char *name = rb_id2name(id);
    /* The lexer uses keyword_nil when recovering from an invalid name. */
    if (!name) return 0;
    return pm_parser_constant_insert(q->parser, (const uint8_t *)name, strlen(name));
}

static pm_constant_id_t
p3_text_name(struct parse3_data *q, p3_value_t value)
{
    if (!p3_text_p(value))
        return 0;
    size_t length = p3_text_size(value);
    if (length == 2 && p3_text_ptr(value)[1] == '@' &&
        (p3_text_ptr(value)[0] == '!' || p3_text_ptr(value)[0] == '~'))
        length--;
    return pm_parser_constant_insert(q->parser, (const uint8_t *)p3_text_ptr(value), length);
}

static pm_node_list_t
p3_list(struct parse3_data *q, p3_value_t value)
{
    pm_node_list_t list = {0};
    if (p3_sequence_p(value) && value.sequence->nodes_only) {
        struct p3_sequence *sequence = value.sequence;
        if (sequence->finalized.size != sequence->nodes.size) {
            sequence->finalized.size = sequence->nodes.size;
            sequence->finalized.nodes = pm_arena_memdup(q->arena, sequence->nodes.nodes,
                sequence->nodes.size * sizeof(pm_node_t *), PRISM_ALIGNOF(pm_node_t *));
        }
        return sequence->finalized;
    }
    if (p3_sequence_p(value)) {
        for (long i = 0; i < p3_sequence_size(value); i++) {
            pm_node_list_t next = p3_list(q, p3_sequence_at(value, i));
            for (uint32_t j = 0; j < next.size; j++)
                pm_node_list_append(q->arena, &list, next.nodes[j]);
        }
    }
    else {
        pm_node_t *node = p3_node(value);
        if (node)
            pm_node_list_append(q->arena, &list, node);
    }
    return list;
}

static pm_statements_node_t *
p3_statements_with_newline(struct parse3_data *q, p3_value_t value, bool newline)
{
    pm_node_t *node = p3_node(value);
    if (node && node->type == PM_STATEMENTS_NODE)
        return ((pm_statements_node_t *)node)->body.size ? (pm_statements_node_t *)node : NULL;
    pm_node_list_t body = p3_list(q, value);
    if (!body.size)
        return NULL;
    pm_statements_node_t *stmts =
        NEW_PM_NODE(statements, STATEMENTS, p3_join(body.nodes[0]->location, body.nodes[body.size - 1]->location));
    stmts->body = body;
    if (newline) {
        for (uint32_t i = 0; i < body.size; i++)
            body.nodes[i]->flags |= PM_NODE_FLAG_NEWLINE;
    }
    return stmts;
}

static pm_statements_node_t *
p3_statements(struct parse3_data *q, p3_value_t value)
{
    return p3_statements_with_newline(q, value, true);
}

static pm_arguments_node_t *
p3_args(struct parse3_data *q, p3_value_t value)
{
    pm_node_list_t args = p3_list(q, value);
    if (!args.size)
        return NULL;
    pm_arguments_node_t *node =
        NEW_PM_NODE(arguments, ARGUMENTS, p3_join(args.nodes[0]->location, args.nodes[args.size - 1]->location));
    node->arguments = args;
    return node;
}

static bool
parser_numbered_param(struct parser_params *p, int n)
{
    if (n < 0) return false;

    if (DVARS_TERMINAL_P(p->lvtbl->args) || DVARS_TERMINAL_P(p->lvtbl->args->prev)) {
        return false;
    }
    if (p->max_numparam == ORDINAL_PARAM) {
        compile_error(p, "ordinary parameter is defined");
        return false;
    }
    struct vtable *args = p->lvtbl->args;
    if (p->max_numparam < n) {
        p->max_numparam = n;
    }
    while (n > args->pos) {
        vtable_add(args, NUMPARAM_IDX_TO_ID(args->pos+1));
    }
    return true;
}

static void
implicit_parameter_error(struct parser_params *p, const pm_node_t *used, const char *message, const char *note)
{
    VALUE error = rb_sprintf("%s\n%s:%d: %s", message, p->ruby_sourcefile, parse3_node_line(p, used), note);
#ifdef RIPPER
    compile_error(p, "%"PRIsVALUE, error);
#else
    rb_code_location_t loc = {
        source_position(p, used->location.start),
        source_position(p, PM_LOCATION_END(&used->location)),
    };
    parse3_compile_error_at(p, p->ruby_sourceline, &loc, error);
#endif
}

static int
numparam_nested_p(struct parser_params *p)
{
    struct local_vars *local = p->lvtbl;
    pm_node_t *outer = local->numparam.outer;
    pm_node_t *inner = local->numparam.inner;
    if (outer || inner) {
        implicit_parameter_error(p, outer ? outer : inner,
                                 outer ? "numbered parameter is already used in outer block" :
                                         "numbered parameter is already used in inner block",
                                 "numbered parameter is already used here");
        return 1;
    }
    return 0;
}

static int
numparam_used_p(struct parser_params *p)
{
    pm_node_t *numparam = p->lvtbl->numparam.current;
    if (numparam) {
        implicit_parameter_error(p, numparam, "'it' is not allowed when a numbered parameter is already used",
                                 "numbered parameter is already used here");
        return 1;
    }
    return 0;
}

static int
it_used_p(struct parser_params *p)
{
    pm_node_t *it = p->lvtbl->it;
    if (it) {
        implicit_parameter_error(p, it, "numbered parameters are not allowed when 'it' is already used",
                                 "'it' is already used here");
        return 1;
    }
    return 0;
}

static pm_node_t *
gettable(struct parser_params *p, ID id, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    if (!id) return 0;
    switch (id) {
      case keyword_nil:
        return (pm_node_t *)NEW_PM_NODE(nil, NIL, loc);
      case keyword_true:
        return (pm_node_t *)NEW_PM_NODE(true, TRUE, loc);
      case keyword_false:
        return (pm_node_t *)NEW_PM_NODE(false, FALSE, loc);
      case keyword_self:
        return (pm_node_t *)NEW_PM_NODE(self, SELF, loc);
      case keyword__LINE__:
        return (pm_node_t *)NEW_PM_NODE(source_line, SOURCE_LINE, loc);
      case keyword__ENCODING__:
        return (pm_node_t *)NEW_PM_NODE(source_encoding, SOURCE_ENCODING, loc);
      case keyword__FILE__: {
        pm_source_file_node_t *node = NEW_PM_NODE(source_file, SOURCE_FILE, loc);
        node->filepath = *pm_parser_filepath(q->parser);
        if (p->frozen_string_literal == 1) node->base.flags |= PM_STRING_FLAGS_FROZEN;
        if (p->frozen_string_literal == 0) node->base.flags |= PM_STRING_FLAGS_MUTABLE;
        return &node->base;
      }
    }
    int type = id_type(id);
    uint32_t depth = 0;
    if (type == ID_LOCAL || type == ID_INTERNAL) {
        ID *used = 0;
        if (dyna_in_block(p) && dvar_defined_ref(p, id, &used, &depth)) {
            if (NUMPARAM_ID_P(id) && (numparam_nested_p(p) || it_used_p(p))) return 0;
        }
        else if (!local_id_ref(p, id, &used) && !local_id_in_options(p, id, &depth)) {
            if (dyna_in_block(p) && NUMPARAM_ID_P(id) &&
                parser_numbered_param(p, NUMPARAM_ID_TO_IDX(id))) {
                if (numparam_nested_p(p) || it_used_p(p)) return 0;
                pm_node_t *node = p3_reference(p, id, type, false, 0, loc);
                if (!p->lvtbl->numparam.current) p->lvtbl->numparam.current = node;
                return node;
            }
            if (dyna_in_block(p) && id == idIt &&
                !(DVARS_TERMINAL_P(p->lvtbl->args) || DVARS_TERMINAL_P(p->lvtbl->args->prev))) {
                if (numparam_used_p(p)) return 0;
                if (p->max_numparam == ORDINAL_PARAM) {
                    compile_error(p, "ordinary parameter is defined");
                    return 0;
                }
                if (!p->it_id) {
                    p->it_id = idItImplicit;
                    vtable_add(p->lvtbl->args, p->it_id);
                }
                pm_node_t *node = (pm_node_t *)NEW_PM_NODE(it_local_variable_read, IT_LOCAL_VARIABLE_READ, loc);
                if (!p->lvtbl->it) p->lvtbl->it = node;
                return node;
            }
            return NEW_VCALL(id, location);
        }
        if (used && type == ID_LOCAL) *used |= LVAR_USED;
    }
    return p3_reference(p, id, type, false, depth, loc);
}

static pm_node_t *
p3_reference(struct parser_params *p, ID id, int type, bool target, uint32_t depth, pm_location_t loc)
{
    struct parse3_data *q = p->prism;
    pm_constant_id_t name = p3_name(q, id);
    switch (type) {
#define P3_READ_CASE(type_id, type, upper)                                                       \
    case type_id: {                                                                              \
        if (target) {                                                                            \
            pm_##type##_target_node_t *n = NEW_PM_NODE(type##_target, upper##_TARGET, loc);      \
            n->name = name;                                                                      \
            return &n->base;                                                                     \
        }                                                                                        \
        pm_##type##_read_node_t *n = NEW_PM_NODE(type##_read, upper##_READ, loc);                \
        n->name = name;                                                                          \
        return &n->base;                                                                         \
    }
      P3_READ_CASE(ID_CONST, constant, CONSTANT)
      P3_READ_CASE(ID_INSTANCE, instance_variable, INSTANCE_VARIABLE)
      P3_READ_CASE(ID_CLASS, class_variable, CLASS_VARIABLE)
      P3_READ_CASE(ID_GLOBAL, global_variable, GLOBAL_VARIABLE)
#undef P3_READ_CASE
      default: {
        if (target) {
            pm_local_variable_target_node_t *n = NEW_PM_NODE(local_variable_target, LOCAL_VARIABLE_TARGET, loc);
            n->name = name;
            n->depth = depth;
            return &n->base;
        }
        pm_local_variable_read_node_t *n = NEW_PM_NODE(local_variable_read, LOCAL_VARIABLE_READ, loc);
        n->name = name;
        n->depth = depth;
        return &n->base;
      }
    }
}

static pm_node_t *p3_parameter(struct parse3_data *q, p3_value_t value);
static void
p3_target_elements(struct parse3_data *q, p3_value_t value, pm_node_list_t *list)
{
    if (p3_sequence_p(value)) {
        for (long i = 0; i < p3_sequence_size(value); i++)
            p3_target_elements(q, p3_sequence_at(value, i), list);
    }
    else {
        pm_node_t *node = p3_node(value);
        if (!node)
            node = p3_parameter(q, value);
        if (node)
            pm_node_list_append(q->arena, list, node);
    }
}

static pm_node_t *
p3_multi_target(struct parse3_data *q, p3_value_t values, pm_location_t loc)
{
    pm_multi_target_node_t *n = NEW_PM_NODE(multi_target, MULTI_TARGET, loc);
    pm_node_list_t list = {0};
    p3_target_elements(q, values, &list);
    bool rest = false;
    for (uint32_t i = 0; i < list.size; i++) {
        if (list.nodes[i]->type == PM_SPLAT_NODE || list.nodes[i]->type == PM_IMPLICIT_REST_NODE) {
            n->rest = list.nodes[i];
            rest = true;
        }
        else
            pm_node_list_append(q->arena, rest ? &n->rights : &n->lefts, list.nodes[i]);
    }
    if (!n->rest && p3_sequence_p(values) && values.sequence->trailing_comma.length)
        n->rest = (pm_node_t *)NEW_PM_NODE(implicit_rest, IMPLICIT_REST, values.sequence->trailing_comma);

    return &n->base;
}

static pm_node_t *
p3_write(struct parse3_data *q, pm_node_t *target, pm_node_t *value, pm_location_t loc, pm_location_t op)
{
    if (!target) return (pm_node_t *)NEW_PM_NODE(error_recovery, ERROR_RECOVERY, loc);
    switch (target->type) {
#define P3_WRITE_CASE(type, upper)                                                                           \
    case PM_##upper##_TARGET_NODE: {                                                                         \
        pm_##type##_write_node_t *n = NEW_PM_NODE(type##_write, upper##_WRITE, loc);                                  \
        n->name = ((pm_##type##_target_node_t *)target)->name;                                               \
        n->name_loc = target->location;                                                                      \
        n->value = value;                                                                                    \
        n->operator_loc = op;                                                                                \
        return &n->base;                                                                                     \
    }
      P3_WRITE_CASE(constant, CONSTANT)
      case PM_CONSTANT_PATH_TARGET_NODE: {
        pm_constant_path_target_node_t *t = (pm_constant_path_target_node_t *)target;
        pm_constant_path_node_t *path = NEW_PM_NODE(constant_path, CONSTANT_PATH, target->location);
        path->parent = t->parent;
        path->name = t->name;
        path->name_loc = t->name_loc;
        path->delimiter_loc = t->delimiter_loc;
        pm_constant_path_write_node_t *n = NEW_PM_NODE(constant_path_write, CONSTANT_PATH_WRITE, loc);
        n->target = path;
        n->value = value;
        n->operator_loc = op;
        return &n->base;
      }
      P3_WRITE_CASE(global_variable, GLOBAL_VARIABLE)
      P3_WRITE_CASE(instance_variable, INSTANCE_VARIABLE)
      case PM_LOCAL_VARIABLE_TARGET_NODE: {
        pm_local_variable_target_node_t *local = (pm_local_variable_target_node_t *)target;
        pm_local_variable_write_node_t *n = NEW_PM_NODE(local_variable_write, LOCAL_VARIABLE_WRITE, loc);
        n->name = local->name;
        n->depth = local->depth;
        n->name_loc = target->location;
        n->value = value;
        n->operator_loc = op;
        return &n->base;
      }
      case PM_MULTI_TARGET_NODE: {
        pm_multi_target_node_t *t = (pm_multi_target_node_t *)target;
        pm_multi_write_node_t *n = NEW_PM_NODE(multi_write, MULTI_WRITE, loc);
        n->lefts = t->lefts;
        n->rest = t->rest;
        n->rights = t->rights;
        n->lparen_loc = t->lparen_loc;
        n->rparen_loc = t->rparen_loc;
        n->operator_loc = op;
        n->value = value;
        return &n->base;
      }
      P3_WRITE_CASE(class_variable, CLASS_VARIABLE)
#undef P3_WRITE_CASE
      case PM_CALL_TARGET_NODE: {
        pm_call_target_node_t *t = (pm_call_target_node_t *)target;
        pm_call_node_t *n = NEW_PM_NODE(call, CALL, loc);
        const pm_constant_t *name = pm_parser_constant_at(q->parser, pm_constant_id_index(t->name));
        p3_value_t setter = p3_text_new(q, (const char *)pm_constant_start(name), pm_constant_length(name));
        p3_text_cat(q, setter, "=");
        n->receiver = t->receiver;
        n->name = p3_text_name(q, setter);
        n->message_loc = t->message_loc;
        n->call_operator_loc = t->call_operator_loc;
        n->base.flags = PM_CALL_NODE_FLAGS_ATTRIBUTE_WRITE | t->base.flags;
        n->equal_loc = op;
        n->arguments = p3_args(q, P3_WRAP(value));
        return &n->base;
      }
      case PM_INDEX_TARGET_NODE: {
        pm_index_target_node_t *t = (pm_index_target_node_t *)target;
        pm_call_node_t *n = NEW_PM_NODE(call, CALL, loc);
        n->receiver = t->receiver;
        n->base.flags |= t->base.flags & (PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY | PM_CALL_NODE_FLAGS_SAFE_NAVIGATION);
        n->name = pm_parser_constant_insert(q->parser, (const uint8_t *)"[]=", 3);
        n->opening_loc = t->opening_loc;
        n->closing_loc = t->closing_loc;
        n->message_loc = p3_join(n->opening_loc, n->closing_loc);
        n->equal_loc = op;
        n->arguments = t->arguments;
        if (!n->arguments)
            n->arguments = NEW_PM_NODE(arguments, ARGUMENTS, value->location);
        pm_node_list_append(q->arena, &n->arguments->arguments, value);
        n->base.flags |= PM_CALL_NODE_FLAGS_ATTRIBUTE_WRITE;
        return &n->base;
      }
      case PM_ERROR_RECOVERY_NODE:
        return target;
      default:
        rb_raise(rb_eSyntaxError, "parse3.y: invalid assignment target %d", target->type);
    }
}

static void p3_delimiters(struct parse3_data *q, p3_value_t value, pm_location_t *opening, pm_location_t *closing);
static pm_call_node_t *
p3_call(struct parse3_data *q, pm_node_t *receiver, ID name, p3_value_t args, pm_location_t loc)
{
    pm_call_node_t *n = NEW_PM_NODE(call, CALL, loc);
    n->receiver = receiver;
    n->name = p3_name(q, name);
    n->arguments = p3_args(q, args);
    p3_delimiters(q, args, &n->opening_loc, &n->closing_loc);
    if (n->arguments && n->arguments->arguments.size) {
        pm_node_list_t *list = &n->arguments->arguments;
        if (list->nodes[list->size - 1]->type == PM_BLOCK_ARGUMENT_NODE) {
            n->block = list->nodes[--list->size];
            if (!list->size)
                n->arguments = NULL;
        }
    }
    if (!receiver || receiver->type == PM_SELF_NODE)
        n->base.flags |= PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY;
    return n;
}

static pm_node_t *
p3_expression(struct parse3_data *q, p3_value_t value)
{
    if (!p3_sequence_p(value))
        return p3_node(value);
    pm_array_node_t *n = NEW_PM_NODE(array, ARRAY, p3_vloc(value));
    n->elements = p3_list(q, value);
    return &n->base;
}

static pm_node_t *
p3_as_node(struct parser_params *p, p3_value_t value)
{
    pm_node_t *n = p3_node(value);
    if (n)
        return n;
    if (p3_sequence_p(value))
        return p3_expression(p->prism, value);
    return NULL;
}


static pm_node_t *
p3_parameter_node(struct parse3_data *q, pm_node_t *node)
{
    if (!node)
        return NULL;
    if (node->type == PM_LOCAL_VARIABLE_READ_NODE || node->type == PM_LOCAL_VARIABLE_TARGET_NODE) {
        pm_constant_id_t name = node->type == PM_LOCAL_VARIABLE_READ_NODE
                                    ? ((pm_local_variable_read_node_t *)node)->name
                                    : ((pm_local_variable_target_node_t *)node)->name;
        pm_required_parameter_node_t *parameter = NEW_PM_NODE(required_parameter, REQUIRED_PARAMETER, node->location);
        parameter->name = name;
        return &parameter->base;
    }
    if (node->type == PM_MULTI_TARGET_NODE) {
        pm_multi_target_node_t *target = (pm_multi_target_node_t *)node;
        for (uint32_t i = 0; i < target->lefts.size; i++)
            target->lefts.nodes[i] = p3_parameter_node(q, target->lefts.nodes[i]);
        for (uint32_t i = 0; i < target->rights.size; i++)
            target->rights.nodes[i] = p3_parameter_node(q, target->rights.nodes[i]);
        target->rest = p3_parameter_node(q, target->rest);
    }
    else if (node->type == PM_SPLAT_NODE)
        ((pm_splat_node_t *)node)->expression = p3_parameter_node(q, ((pm_splat_node_t *)node)->expression);
    return node;
}

static pm_node_t *
p3_parameter(struct parse3_data *q, p3_value_t value)
{
    if (p3_node(value))
        return p3_parameter_node(q, p3_node(value));
    if (p3_sequence_p(value))
        return p3_parameter_node(q, p3_multi_target(q, value, p3_vloc(value)));
    return NULL;
}

static pm_node_list_t
p3_parameters_list(struct parse3_data *q, p3_value_t value)
{
    pm_node_list_t list = {0};
    if (p3_sequence_p(value)) {
        for (long i = 0; i < p3_sequence_size(value); i++) {
            pm_node_t *n = p3_parameter(q, p3_sequence_at(value, i));
            if (n)
                pm_node_list_append(q->arena, &list, n);
        }
    }
    else {
        pm_node_t *n = p3_parameter(q, value);
        if (n)
            pm_node_list_append(q->arena, &list, n);
    }
    return list;
}

static void
p3_string_bounds(struct parse3_data *q, pm_node_t *node, pm_location_t *opening, pm_location_t *closing)
{
    pm_location_t loc = node->location;
    uint32_t depth = 0;
    for (long i = p3_token_start(q, loc.start); i < q->tokens.size; i++) {
        p3_value_t token = p3_token_at(q, i);
        int kind = token.token->kind;
        pm_location_t t = p3_vloc(token);
        bool begin = kind == tSTRING_BEG || (kind == tSYMBEG && p3_text_size(token) > 1) ||
                     kind == tXSTRING_BEG || kind == tREGEXP_BEG || kind == tHEREDOC_BEG ||
                     kind == tWORDS_BEG || kind == tQWORDS_BEG || kind == tSYMBOLS_BEG ||
                     kind == tQSYMBOLS_BEG;
        if (!depth) {
            if (!begin || t.start < loc.start || t.start > loc.start + loc.length)
                continue;
            *opening = t;
            depth = 1;
            continue;
        }
        if (begin)
            depth++;
        else if (kind == tSTRING_END || kind == tREGEXP_END || kind == tHEREDOC_END || kind == tLABEL_END) {
            if (!--depth) {
                *closing = t;
                return;
            }
        }
    }
}

/* Quoted labels reach the grammar as string parts, without string_literal!. */
static pm_node_t *
p3_label(struct parse3_data *q, pm_node_t *node, pm_location_t full)
{
    pm_symbol_node_t *symbol;
    if (!node) rb_raise(rb_eSyntaxError, "parse3.y: invalid label");
    if (node->type == PM_SYMBOL_NODE || node->type == PM_INTERPOLATED_SYMBOL_NODE)
        return node;
    if (node->type == PM_STRING_NODE) {
        node->type = PM_SYMBOL_NODE;
        return node;
    }
    if (node->type != PM_INTERPOLATED_STRING_NODE)
        rb_raise(rb_eSyntaxError, "parse3.y: invalid quoted label");
    pm_interpolated_string_node_t *parts = (pm_interpolated_string_node_t *)node;
    pm_location_t opening = {0}, closing = {0};
    uint32_t first = node->location.start;
    for (long i = 0; i < q->tokens.size; i++) {
        p3_value_t token = p3_token_at(q, i);
        pm_location_t loc = p3_vloc(token);
        int kind = token.token->kind;
        if (loc.start < full.start || loc.start + loc.length > full.start + full.length)
            continue;
        if (kind == tSTRING_BEG && loc.start <= first)
            opening = loc;
        if (kind == tLABEL_END && loc.start >= first) {
            closing = loc;
            break;
        }
    }
    parts->opening_loc = opening;
    parts->closing_loc = closing;
    parts->base.location = p3_join(opening, closing);
    bool plain = true;
    size_t length = 0;
    for (uint32_t i = 0; i < parts->parts.size; i++) {
        pm_node_t *part = parts->parts.nodes[i];
        if (part->type != PM_STRING_NODE) {
            plain = false;
            break;
        }
        length += pm_string_length(&((pm_string_node_t *)part)->unescaped);
    }
    if (!plain) {
        parts->base.type = PM_INTERPOLATED_SYMBOL_NODE;
        return &parts->base;
    }
    uint8_t *bytes = pm_arena_alloc(q->arena, length + 1, 1);
    size_t offset = 0;
    for (uint32_t i = 0; i < parts->parts.size; i++) {
        pm_string_node_t *part = (pm_string_node_t *)parts->parts.nodes[i];
        size_t size = pm_string_length(&part->unescaped);
        memcpy(bytes + offset, pm_string_source(&part->unescaped), size);
        offset += size;
    }
    bytes[length] = 0;
    symbol = NEW_PM_NODE(symbol, SYMBOL, parts->base.location);
    symbol->opening_loc = opening;
    symbol->closing_loc = closing;
    if (parts->parts.size)
        symbol->content_loc =
            (pm_location_t){opening.start + opening.length, closing.start - opening.start - opening.length};
    pm_string_init(&symbol->unescaped, bytes, length);
    return &symbol->base;
}

static void
p3_literal_string_flags(struct parser_params *p, pm_node_t *node)
{
    node->flags &= ~(PM_NODE_FLAG_STATIC_LITERAL | PM_STRING_FLAGS_FROZEN | PM_STRING_FLAGS_MUTABLE);
    if (p->frozen_string_literal == 1)
        node->flags |= PM_NODE_FLAG_STATIC_LITERAL | PM_STRING_FLAGS_FROZEN;
    else if (p->frozen_string_literal == 0)
        node->flags |= PM_STRING_FLAGS_MUTABLE;
}

static void
p3_escaped_encoding(struct parser_params *p, pm_node_t *node, const uint8_t *source, size_t length)
{
    if (p->lex.strterm) {
        int func = strterm_is_heredoc(p->lex.strterm) ? p->lex.strterm->u.heredoc.func
                                                      : p->lex.strterm->u.literal.func;
        if (!(func & STR_FUNC_EXPAND))
            return;
    }
    bool forced = false, unicode = false;
    for (size_t i = 0; i + 1 < length; i++)
        if (source[i] == '\\') {
            uint8_t next = source[++i];
            if (next == 'u') {
                size_t cursor = i + 1;
                bool braces = cursor < length && source[cursor] == '{';
                if (braces)
                    cursor++;
                do {
                    unsigned value = 0;
                    size_t digits = 0;
                    while (cursor < length && (braces || digits < 4)) {
                        uint8_t c = source[cursor];
                        unsigned n;
                        if (c >= '0' && c <= '9')
                            n = c - '0';
                        else if (c >= 'a' && c <= 'f')
                            n = c - 'a' + 10;
                        else if (c >= 'A' && c <= 'F')
                            n = c - 'A' + 10;
                        else
                            break;
                        value = value * 16 + n;
                        cursor++;
                        digits++;
                    }
                    if (!digits)
                        break;
                    if (value > 127)
                        unicode = true;
                    if (!braces)
                        break;
                    while (cursor < length && (source[cursor] == ' ' || source[cursor] == '\t'))
                        cursor++;
                } while (cursor < length && source[cursor] != '}');
            }
            if (next == 'x') {
                unsigned value = 0;
                size_t digits = 0;
                while (i + 1 < length && digits < 2) {
                    uint8_t c = source[i + 1];
                    unsigned n;
                    if (c >= '0' && c <= '9')
                        n = c - '0';
                    else if (c >= 'a' && c <= 'f')
                        n = c - 'a' + 10;
                    else if (c >= 'A' && c <= 'F')
                        n = c - 'A' + 10;
                    else
                        break;
                    value = value * 16 + n;
                    i++;
                    digits++;
                }
                if (value > 127)
                    forced = true;
            }
            else if (next >= '0' && next <= '7') {
                unsigned value = next - '0';
                for (unsigned digits = 1;
                     i + 1 < length && digits < 3 && source[i + 1] >= '0' && source[i + 1] <= '7'; digits++)
                    value = value * 8 + source[++i] - '0';
                if ((value & 255) > 127)
                    forced = true;
            }
            else if (next == 'M')
                forced = true;
        }
    if (unicode || (forced && p->enc == rb_utf8_encoding()))
        node->flags |= PM_STRING_FLAGS_FORCED_UTF8_ENCODING;
    else if (forced && p->enc == rb_usascii_encoding())
        node->flags |= PM_STRING_FLAGS_FORCED_BINARY_ENCODING;
}

static void
parse3_string_begin(struct parser_params *p)
{
    struct parse3_data *q = p->prism;
    q->string_lexing = true;
    if (q->string_segment_start == UINT32_MAX) {
        q->string_segment_start = cursor_offset(p, p->lex.ptok);
        q->string_squiggly = false;
        if (p->lex.strterm && strterm_is_heredoc(p->lex.strterm)) {
            pm_location_t opening;
            parse3_set_location_from_strterm_heredoc(p, &p->lex.strterm->u.heredoc, &opening);
            q->string_squiggly = opening.length >= 3 && RSTRING_PTR(q->source)[opening.start + 2] == '~';
        }
    }
}

static void
parse3_string_boundary(struct parser_params *p, bool before)
{
    struct parse3_data *q = p->prism;
    if (!q || q->string_segment_start == UINT32_MAX ||
        (!q->string_lexing && !(p->lex.strterm && strterm_is_heredoc(p->lex.strterm))))
        return;
    if (before) {
        uint32_t end = cursor_offset(p, p->lex.pend);
        if (end >= q->string_segment_start)
            p3_segment_append(q, q->string_segment_start, end, (uint32_t)p->tokidx);
    }
    else
        q->string_segment_start = p->lex.line_offset;
}

static void
parse3_heredoc_start(struct parser_params *p, rb_strterm_heredoc_t *here)
{
    struct parse3_data *q = p->prism;
    q->string_segments.size = 0;
    q->string_segment_start = UINT32_MAX;
    q->string_lexing = false;
    pm_location_t opening;
    parse3_set_location_from_strterm_heredoc(p, here, &opening);
    q->string_squiggly = opening.length >= 3 && RSTRING_PTR(q->source)[opening.start + 2] == '~';
}

static p3_value_t
p3_quoted_heredoc_parts(struct parser_params *p, pm_string_node_t *string)
{
    struct parse3_data *q = p->prism;
    uint32_t raw = string->content_loc.start, end = raw + string->content_loc.length;
    const uint8_t *value = pm_string_source(&string->unescaped);
    size_t size = pm_string_length(&string->unescaped), offset = 0;
    pm_interpolated_string_node_t *parts =
        NEW_PM_NODE(interpolated_string, INTERPOLATED_STRING, string->base.location);
    while (raw < end && offset < size) {
        const char *newline = memchr(RSTRING_PTR(q->source) + raw, '\n', end - raw);
        uint32_t next = newline ? (uint32_t)(newline - RSTRING_PTR(q->source)) + 1 : end;
        const uint8_t *cooked = memchr(value + offset, '\n', size - offset);
        size_t count = cooked ? (size_t)(cooked - value) + 1 - offset : size - offset;
        pm_string_node_t *part = NEW_PM_NODE(string, STRING, ((pm_location_t){raw, next - raw}));
        part->content_loc = part->base.location;
        pm_string_init(&part->unescaped, value + offset, count);
        p3_literal_string_flags(p, &part->base);
        pm_node_list_append(q->arena, &parts->parts, &part->base);
        raw = next;
        offset += count;
    }
    if (offset != size || parts->parts.size < 2)
        return P3_WRAP(string);
    return P3_WRAP(parts);
}

static p3_value_t
p3_string_segments(struct parser_params *p, pm_string_node_t *string)
{
    struct parse3_data *q = p->prism;
    long count = q->string_segments.size;
    if (!count) {
        if (q->string_squiggly && p->lex.strterm) {
            int func = strterm_is_heredoc(p->lex.strterm) ? p->lex.strterm->u.heredoc.func
                                                          : p->lex.strterm->u.literal.func;
            if (!(func & STR_FUNC_EXPAND))
                return p3_quoted_heredoc_parts(p, string);
        }
        return P3_WRAP(string);
    }
    uint32_t cooked_length = (uint32_t)pm_string_length(&string->unescaped);
    uint32_t previous_end = q->string_segments.values[count - 1].cooked_end;
    uint32_t final = cursor_offset(p, p->lex.pcur);
    if (final >= q->string_segment_start && (previous_end < cooked_length || q->string_segment_start < final))
        p3_segment_append(q, q->string_segment_start, final, cooked_length);
    count = q->string_segments.size;
    bool split = q->string_squiggly && count > 1;
    for (long i = 1; i < count; i++)
        if (q->string_segments.values[i - 1].end !=
            q->string_segments.values[i].start)
            split = true;
    if (!split)
        return P3_WRAP(string);
    pm_interpolated_string_node_t *parts =
        NEW_PM_NODE(interpolated_string, INTERPOLATED_STRING, string->base.location);
    uint32_t offset = 0;
    for (long i = 0; i < count; i++) {
        struct p3_string_segment segment = q->string_segments.values[i];
        uint32_t start = segment.start, end = segment.end,
                 cooked_end = segment.cooked_end;
        if (cooked_end > cooked_length || cooked_end < offset || end < start)
            continue;
        if (!q->string_squiggly && i + 1 < count &&
            end != q->string_segments.values[i + 1].start && end > start &&
            RSTRING_PTR(q->source)[end - 1] == '\n') {
            uint32_t newline = end - 1;
            if (newline > start && RSTRING_PTR(q->source)[newline - 1] == '\r')
                newline--;
            uint32_t slash = newline;
            while (slash > start && RSTRING_PTR(q->source)[slash - 1] == '\\')
                slash--;
            if ((newline - slash) % 2)
                end = newline;
        }
        if (end == start && cooked_end == offset)
            continue;
        pm_string_node_t *part = NEW_PM_NODE(string, STRING, ((pm_location_t){start, end - start}));
        part->content_loc = part->base.location;
        pm_string_init(&part->unescaped, pm_string_source(&string->unescaped) + offset, cooked_end - offset);
        p3_literal_string_flags(p, &part->base);
        p3_escaped_encoding(p, &part->base, (const uint8_t *)RSTRING_PTR(q->source) + start, end - start);
        pm_node_list_append(q->arena, &parts->parts, &part->base);
        offset = cooked_end;
    }
    if (offset != cooked_length || parts->parts.size < 2)
        return P3_WRAP(string);
    parts->base.location =
        p3_join(parts->parts.nodes[0]->location, parts->parts.nodes[parts->parts.size - 1]->location);
    return P3_WRAP(parts);
}

static p3_value_t
parse3_string(struct parser_params *p, rb_parser_string_t *string)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc;
    parse3_set_location(p, &loc);
    if (q->tokens.size) {
        p3_value_t last = p3_token_at(q, q->tokens.size - 1);
        if (last.token->kind == tHEREDOC_END) {
            for (long i = q->tokens.size - 2; i >= 0; i--) {
                p3_value_t token = p3_token_at(q, i);
                if (token.token->kind == tSTRING_CONTENT) {
                    loc = p3_vloc(token);
                    break;
                }
            }
        }
    }
    pm_string_node_t *n = NEW_PM_NODE(string, STRING, loc);
    n->content_loc = loc;
    p3_literal_string_flags(p, &n->base);
    if (loc.start + loc.length <= (uint32_t)RSTRING_LEN(q->source))
        p3_escaped_encoding(p, &n->base, (const uint8_t *)RSTRING_PTR(q->source) + loc.start, loc.length);
    const uint8_t *copy = pm_arena_memdup(q->arena, string->ptr, string->len, 1);
    pm_string_init(&n->unescaped, copy, string->len);
    if (string->enc != p->enc) {
        if (string->enc == rb_utf8_encoding())
            n->base.flags |= PM_STRING_FLAGS_FORCED_UTF8_ENCODING;
        else if (string->enc == rb_ascii8bit_encoding())
            n->base.flags |= PM_STRING_FLAGS_FORCED_BINARY_ENCODING;
    }
    return p3_string_segments(p, n);
}

static pm_node_t *
new_number_literal(struct parser_params *p, enum yytokentype type, int base, int seen_point, enum rb_numeric_type numeric_type)
{
    struct parse3_data *q = p->prism;
    /* Use the same bytes that the normal or delayed scan will dispatch. */
    rb_parser_string_t *delayed = p->delayed.token;
    const char *source = delayed ? delayed->ptr : p->lex.ptok;
    size_t length = delayed ? delayed->len : p->lex.pcur - p->lex.ptok;
    const uint8_t *start = (const uint8_t *)source, *end = start + length;
    if (type == tIMAGINARY)
        end--;
    if (numeric_type == rational_literal)
        end--;

    pm_integer_base_t integer_base = PM_INTEGER_BASE_DECIMAL;
    pm_node_flags_t flags = PM_INTEGER_BASE_FLAGS_DECIMAL;
    switch (base) {
      case 2:
        integer_base = PM_INTEGER_BASE_BINARY;
        flags = PM_INTEGER_BASE_FLAGS_BINARY;
        break;
      case 8:
        integer_base = PM_INTEGER_BASE_OCTAL;
        flags = PM_INTEGER_BASE_FLAGS_OCTAL;
        break;
      case 16:
        integer_base = PM_INTEGER_BASE_HEXADECIMAL;
        flags = PM_INTEGER_BASE_FLAGS_HEXADECIMAL;
        break;
    }

    /* The scan event supplies the final location, including delayed tokens. */
    pm_location_t loc = {0};
    pm_node_t *numeric;
    switch (numeric_type) {
      case integer_literal: {
        pm_integer_node_t *n = NEW_PM_NODE(integer, INTEGER, loc);
        pm_integer_parse(q->arena, &n->value, integer_base, start, end);
        n->base.flags |= flags;
        numeric = &n->base;
        break;
      }
      case float_literal: {
        pm_float_node_t *n = NEW_PM_NODE(float, FLOAT, loc);
        p3_value_t cleaned = p3_text_without_underscores(q, source, length);
        n->value = ruby_strtod(p3_text_ptr(cleaned), NULL);
        numeric = &n->base;
        break;
      }
      case rational_literal: {
        pm_rational_node_t *n = NEW_PM_NODE(rational, RATIONAL, loc);
        n->base.flags |= flags;
        if (seen_point)
            pm_integer_parse_rational(q->arena, &n->numerator, &n->denominator, start, end);
        else {
            pm_integer_parse(q->arena, &n->numerator, integer_base, start, end);
            n->denominator = pm_integer_uint64(1);
        }
        numeric = &n->base;
        break;
      }
      default:
        rb_bug("unexpected numeric type: %d", numeric_type);
    }
    if (type == tIMAGINARY) {
        pm_imaginary_node_t *n = NEW_PM_NODE(imaginary, IMAGINARY, loc);
        n->numeric = numeric;
        numeric = &n->base;
    }
    return numeric;
}

static p3_value_t
parse3_scan(struct parser_params *p, int kind, p3_value_t raw)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *p->yylloc;
    loc.length = (uint32_t)p3_text_size(raw);
    raw.token->location = loc;
    raw.token->kind = kind;
    p3_token_append(q, raw.token);
#ifdef RIPPER
    VALUE ruby_raw = rb_enc_str_new(raw.token->bytes, raw.token->length, raw.token->encoding);
    VALUE event = ripper_dispatch1(p, ripper_token2eventid(kind), ruby_raw);
    if (kind != tHEREDOC_END) p->s_value = event;
#endif
    switch (kind) {
      case k__END__:
        q->parser->data_loc = (pm_location_t){loc.start, (uint32_t)RSTRING_LEN(q->source) - loc.start};
        q->parser->source_end = q->parser->start + loc.start;
        return raw;
      case tINTEGER:
      case tFLOAT:
      case tRATIONAL:
      case tIMAGINARY: {
        pm_node_t *numeric = p3_node(q->literal);
        numeric->location = loc;
        if (kind == tIMAGINARY) {
            pm_node_t *child = ((pm_imaginary_node_t *)numeric)->numeric;
            child->location = loc;
            child->location.length--;
        }
        return q->literal;
      }
      case tSTRING_CONTENT:
      case tCHAR: {
        pm_node_t *existing = p3_node(p->prism->literal);
        if (existing && existing->type == PM_INTERPOLATED_STRING_NODE)
            return p->prism->literal;
        if (existing && existing->type == PM_STRING_NODE) {
            existing->location = loc;
            p3_escaped_encoding(p, existing, (const uint8_t *)p3_text_ptr(raw), p3_text_size(raw));
            pm_string_node_t *string = (pm_string_node_t *)existing;
            string->content_loc = loc;
            if (kind == tCHAR && loc.length) {
                string->opening_loc = (pm_location_t){loc.start, 1};
                string->content_loc = (pm_location_t){loc.start + 1, loc.length - 1};
            }
            return p->prism->literal;
        }
        pm_string_node_t *n = NEW_PM_NODE(string, STRING, loc);
        p3_value_t content = p3_text_p(p->prism->literal) ? p->prism->literal : raw;
        const uint8_t *copy =
            pm_arena_memdup(q->arena, p3_text_ptr(content), p3_text_size(content), PRISM_ALIGNOF(uint8_t));
        pm_string_init(&n->unescaped, copy, p3_text_size(content));
        n->content_loc = loc;
        p3_literal_string_flags(p, &n->base);
        p3_escaped_encoding(p, &n->base, (const uint8_t *)p3_text_ptr(raw), p3_text_size(raw));
        if (kind == tCHAR && loc.length) {
            n->opening_loc = (pm_location_t){loc.start, 1};
            n->content_loc = (pm_location_t){loc.start + 1, loc.length - 1};
        }
        return P3_WRAP(n);
      }
      case tNTH_REF: {
        pm_numbered_reference_read_node_t *n = NEW_PM_NODE(numbered_reference_read, NUMBERED_REFERENCE_READ, loc);
        unsigned long number = strtoul(p3_text_ptr(raw) + 1, NULL, 10);
        n->number = number > INT_MAX ? 0 : (uint32_t)number;
        return P3_WRAP(n);
      }
      case tBACK_REF: {
        pm_back_reference_read_node_t *n = NEW_PM_NODE(back_reference_read, BACK_REFERENCE_READ, loc);
        n->name = p3_text_name(q, raw);
        return P3_WRAP(n);
      }
      default:
        return raw;
    }
}


struct p3_dedent {
    struct parse3_data *data;
    int width;
    bool line_start;
};

struct p3_scope {
    struct parse3_data *data;
    struct p3_scope *outer;
    pm_constant_id_list_t *locals;
    bool in_parameter_default;
};
static pm_constant_id_list_t *
p3_scope_locals(pm_node_t *node)
{
    switch (node->type) {
      case PM_PROGRAM_NODE:
        return &((pm_program_node_t *)node)->locals;
      case PM_DEF_NODE:
        return &((pm_def_node_t *)node)->locals;
      case PM_CLASS_NODE:
        return &((pm_class_node_t *)node)->locals;
      case PM_MODULE_NODE:
        return &((pm_module_node_t *)node)->locals;
      case PM_SINGLETON_CLASS_NODE:
        return &((pm_singleton_class_node_t *)node)->locals;
      case PM_BLOCK_NODE:
        return &((pm_block_node_t *)node)->locals;
      case PM_LAMBDA_NODE:
        return &((pm_lambda_node_t *)node)->locals;
      default:
        return NULL;
    }
}
static void
p3_visit_optional(const pm_node_t *node, pm_visit_callback_t visitor, void *data)
{
    if (node)
        pm_visit_node(node, visitor, data);
}

/* Receivers and superclass expressions run in the enclosing lexical scope. */
static void
p3_visit_outer(pm_node_t *node, pm_visit_callback_t visitor, void *data)
{
    switch (node->type) {
      case PM_DEF_NODE:
        p3_visit_optional(((pm_def_node_t *)node)->receiver, visitor, data);
        break;
      case PM_CLASS_NODE:
        p3_visit_optional(((pm_class_node_t *)node)->constant_path, visitor, data);
        p3_visit_optional(((pm_class_node_t *)node)->superclass, visitor, data);
        break;
      case PM_MODULE_NODE:
        p3_visit_optional(((pm_module_node_t *)node)->constant_path, visitor, data);
        break;
      case PM_SINGLETON_CLASS_NODE:
        p3_visit_optional(((pm_singleton_class_node_t *)node)->expression, visitor, data);
        break;
      default:
        break;
    }
}

static void
p3_visit_inner(pm_node_t *node, pm_visit_callback_t visitor, void *data)
{
    switch (node->type) {
      case PM_DEF_NODE:
        p3_visit_optional((pm_node_t *)((pm_def_node_t *)node)->parameters, visitor, data);
        p3_visit_optional(((pm_def_node_t *)node)->body, visitor, data);
        break;
      case PM_CLASS_NODE:
        p3_visit_optional(((pm_class_node_t *)node)->body, visitor, data);
        break;
      case PM_MODULE_NODE:
        p3_visit_optional(((pm_module_node_t *)node)->body, visitor, data);
        break;
      case PM_SINGLETON_CLASS_NODE:
        p3_visit_optional(((pm_singleton_class_node_t *)node)->body, visitor, data);
        break;
      default:
        pm_visit_child_nodes(node, visitor, data);
        break;
    }
}

static bool
p3_has_local(pm_constant_id_list_t *locals, pm_constant_id_t name)
{
    for (uint32_t i = 0; i < locals->size; i++)
        if (locals->ids[i] == name)
            return true;
    return false;
}
static pm_constant_id_t
p3_local_name(pm_node_t *node, bool *parameter, uint32_t **depth)
{
    *parameter = false;
    *depth = NULL;
    switch (node->type) {
      case PM_LOCAL_VARIABLE_READ_NODE:
        *depth = &((pm_local_variable_read_node_t *)node)->depth;
        return ((pm_local_variable_read_node_t *)node)->name;
      case PM_LOCAL_VARIABLE_TARGET_NODE:
        *depth = &((pm_local_variable_target_node_t *)node)->depth;
        return ((pm_local_variable_target_node_t *)node)->name;
      case PM_LOCAL_VARIABLE_WRITE_NODE:
        *depth = &((pm_local_variable_write_node_t *)node)->depth;
        return ((pm_local_variable_write_node_t *)node)->name;
      case PM_LOCAL_VARIABLE_AND_WRITE_NODE:
        *depth = &((pm_local_variable_and_write_node_t *)node)->depth;
        return ((pm_local_variable_and_write_node_t *)node)->name;
      case PM_LOCAL_VARIABLE_OR_WRITE_NODE:
        *depth = &((pm_local_variable_or_write_node_t *)node)->depth;
        return ((pm_local_variable_or_write_node_t *)node)->name;
      case PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE:
        *depth = &((pm_local_variable_operator_write_node_t *)node)->depth;
        return ((pm_local_variable_operator_write_node_t *)node)->name;
#define P3_PARAM_NAME(t, UP)                                                                                 \
    case PM_##UP##_NODE:                                                                                     \
        *parameter = true;                                                                                   \
        return ((pm_##t##_node_t *)node)->name;
      P3_PARAM_NAME(required_parameter, REQUIRED_PARAMETER)
      P3_PARAM_NAME(optional_parameter, OPTIONAL_PARAMETER)
      P3_PARAM_NAME(required_keyword_parameter, REQUIRED_KEYWORD_PARAMETER)
      P3_PARAM_NAME(optional_keyword_parameter, OPTIONAL_KEYWORD_PARAMETER)
      P3_PARAM_NAME(rest_parameter, REST_PARAMETER)
      P3_PARAM_NAME(keyword_rest_parameter, KEYWORD_REST_PARAMETER)
      P3_PARAM_NAME(block_parameter, BLOCK_PARAMETER)
      P3_PARAM_NAME(block_local_variable, BLOCK_LOCAL_VARIABLE)
#undef P3_PARAM_NAME
      default:
        return 0;
    }
}
struct p3_repeated_parameters {
    struct parse3_data *data;
    pm_constant_id_list_t names;
};
static pm_visit_result_t
p3_repeated_parameter(const pm_node_t *raw, void *opaque)
{
    pm_node_t *node = (pm_node_t *)raw;
    struct p3_repeated_parameters *state = opaque;
    if (p3_scope_locals(node))
        return PM_VISIT_SKIP;
    bool parameter;
    uint32_t *depth;
    pm_constant_id_t name = p3_local_name(node, &parameter, &depth);
    if (parameter && name) {
        if (p3_has_local(&state->names, name))
            node->flags |= PM_PARAMETER_FLAGS_REPEATED_PARAMETER;
        else
            pm_constant_id_list_append(state->data->arena, &state->names, name);
    }
    return PM_VISIT_DESCEND;
}

static pm_visit_result_t
p3_collect(const pm_node_t *raw, void *data)
{
    pm_node_t *node = (pm_node_t *)raw;
    struct p3_scope *scope = data;
    if (p3_scope_locals(node)) {
        p3_visit_outer(node, p3_collect, data);
        return PM_VISIT_SKIP;
    }
    bool parameter;
    uint32_t *depth;
    pm_constant_id_t name = p3_local_name(node, &parameter, &depth);
    if (name && node->type != PM_LOCAL_VARIABLE_READ_NODE) {
        bool inherited = false;
        if (!parameter && (!depth || *depth != UINT32_MAX))
            for (struct p3_scope *outer = scope->outer; outer; outer = outer->outer)
                if (p3_has_local(outer->locals, name)) {
                    inherited = true;
                    break;
                }
        if (!inherited && !p3_has_local(scope->locals, name))
            pm_constant_id_list_append(scope->data->arena, scope->locals, name);
    }
    return PM_VISIT_DESCEND;
}
static pm_visit_result_t
p3_resolve(const pm_node_t *raw, void *data)
{
    pm_node_t *node = (pm_node_t *)raw;
    struct p3_scope *scope = data;
    pm_constant_id_list_t *locals = p3_scope_locals(node);
    if (locals) {
        bool block = node->type == PM_BLOCK_NODE || node->type == PM_LAMBDA_NODE;
        struct p3_scope child = {scope->data, block ? scope : NULL, locals, block && scope->in_parameter_default};
        p3_visit_outer(node, p3_resolve, scope);
        p3_visit_inner(node, p3_collect, &child);
        p3_visit_inner(node, p3_resolve, &child);
        return PM_VISIT_SKIP;
    }
    if (node->type == PM_OPTIONAL_PARAMETER_NODE || node->type == PM_OPTIONAL_KEYWORD_PARAMETER_NODE) {
        /* Later parameters and block locals may shadow names in this default. */
        struct p3_scope defaults = *scope;
        defaults.in_parameter_default = true;
        pm_visit_child_nodes(node, p3_resolve, &defaults);
        return PM_VISIT_SKIP;
    }
    if (node->type == PM_LOCAL_VARIABLE_READ_NODE && !scope->in_parameter_default) return PM_VISIT_SKIP;
    bool parameter;
    uint32_t *depth;
    pm_constant_id_t name = p3_local_name(node, &parameter, &depth);
    if (depth && name) {
        uint32_t level = 0;
        for (struct p3_scope *s = scope; s; s = s->outer, level++)
            if (p3_has_local(s->locals, name)) {
                *depth = level;
                break;
            }
    }
    return PM_VISIT_DESCEND;
}

static void
range_op(struct parser_params *p, pm_node_t *node)
{
    if (node == 0) return;

    value_expr(p, node);
    if (node->type == PM_INTEGER_NODE) {
        if (!e_option_supplied(p)) rb_warn0L(parse3_node_line(p, node), "integer literal in flip-flop");
        /* The Prism compiler compares bare integer endpoints with $. */
        return;
    }
    cond0(p, node, COND_IN_FF, true);
}

/* The grammar reduces ranges and regexps before it knows whether they are
 * predicates. These Prism node pairs deliberately have identical layouts. */
static void
cond0(struct parser_params *p, pm_node_t *node, enum cond_type type, bool top)
{
    STATIC_ASSERT(parse3_flip_flop_layout, sizeof(pm_range_node_t) == sizeof(pm_flip_flop_node_t));
    STATIC_ASSERT(parse3_match_layout,
                  sizeof(pm_regular_expression_node_t) == sizeof(pm_match_last_line_node_t));
    STATIC_ASSERT(parse3_interpolated_match_layout, sizeof(pm_interpolated_regular_expression_node_t) ==
                                                        sizeof(pm_interpolated_match_last_line_node_t));
    if (node == 0) return;
    assign_in_cond(p, node);

    switch (node->type) {
      case PM_PARENTHESES_NODE:
        cond0(p, ((pm_parentheses_node_t *)node)->body, type, top);
        break;
      case PM_BEGIN_NODE: {
        pm_begin_node_t *begin = (pm_begin_node_t *)node;
        if (!begin->rescue_clause && !begin->else_clause && !begin->ensure_clause)
            cond0(p, (pm_node_t *)begin->statements, type, top);
        break;
      }

      case PM_INTERPOLATED_STRING_NODE:
      case PM_STRING_NODE:
      case PM_SOURCE_FILE_NODE:
        SWITCH_BY_COND_TYPE(type, warn, "string ");
        break;

      case PM_REGULAR_EXPRESSION_NODE:
        if (!e_option_supplied(p)) SWITCH_BY_COND_TYPE(type, warn, "regex ");
        node->type = PM_MATCH_LAST_LINE_NODE;
        break;

      case PM_INTERPOLATED_REGULAR_EXPRESSION_NODE:
        if (!e_option_supplied(p)) SWITCH_BY_COND_TYPE(type, warning, "regex ");
        node->type = PM_INTERPOLATED_MATCH_LAST_LINE_NODE;
        break;

      case PM_STATEMENTS_NODE: {
        pm_statements_node_t *statements = (pm_statements_node_t *)node;
        pm_node_list_t *body = &statements->body;
        if (body->size)
            cond0(p, body->nodes[body->size - 1], type, top && pm_statements_node_single_expression_p(statements));
        break;
      }

      case PM_AND_NODE:
        cond0(p, ((pm_and_node_t *)node)->left, COND_IN_COND, true);
        cond0(p, ((pm_and_node_t *)node)->right, COND_IN_COND, true);
        break;
      case PM_OR_NODE:
        cond0(p, ((pm_or_node_t *)node)->left, COND_IN_COND, true);
        cond0(p, ((pm_or_node_t *)node)->right, COND_IN_COND, true);
        break;

      case PM_RANGE_NODE:
        if (top) {
            pm_range_node_t *range = (pm_range_node_t *)node;
            range_op(p, range->left);
            range_op(p, range->right);
            node->type = PM_FLIP_FLOP_NODE;
        }
        break;

      case PM_SYMBOL_NODE:
      case PM_INTERPOLATED_SYMBOL_NODE:
        SWITCH_BY_COND_TYPE(type, warning, "symbol ");
        break;

      case PM_SOURCE_LINE_NODE:
      case PM_SOURCE_ENCODING_NODE:
      case PM_INTEGER_NODE:
      case PM_FLOAT_NODE:
      case PM_RATIONAL_NODE:
      case PM_IMAGINARY_NODE:
        SWITCH_BY_COND_TYPE(type, warning, "");
        break;

      default:
        break;
    }
}

static pm_node_t *
cond(struct parser_params *p, pm_node_t *node)
{
    if (node == 0) return 0;
    cond0(p, node, COND_IN_COND, true);
    return node;
}

static pm_node_t *
method_cond(struct parser_params *p, pm_node_t *node)
{
    if (node == 0) return 0;
    cond0(p, node, COND_IN_OP, true);
    return node;
}

static pm_node_t *
p3_shareable(struct parser_params *p, pm_node_t *node, enum rb_parser_shareability shareability)
{
    switch (node->type) {
      case PM_CONSTANT_WRITE_NODE:
      case PM_CONSTANT_AND_WRITE_NODE:
      case PM_CONSTANT_OR_WRITE_NODE:
      case PM_CONSTANT_OPERATOR_WRITE_NODE:
      case PM_CONSTANT_PATH_WRITE_NODE:
      case PM_CONSTANT_PATH_AND_WRITE_NODE:
      case PM_CONSTANT_PATH_OR_WRITE_NODE:
      case PM_CONSTANT_PATH_OPERATOR_WRITE_NODE:
        break;
      default:
        return node;
    }
    pm_node_flags_t flag;
    switch (shareability) {
      case rb_parser_shareable_literal:
        flag = PM_SHAREABLE_CONSTANT_NODE_FLAGS_LITERAL;
        break;
      case rb_parser_shareable_copy:
        flag = PM_SHAREABLE_CONSTANT_NODE_FLAGS_EXPERIMENTAL_COPY;
        break;
      case rb_parser_shareable_everything:
        flag = PM_SHAREABLE_CONSTANT_NODE_FLAGS_EXPERIMENTAL_EVERYTHING;
        break;
      default:
        return node;
    }
    struct parse3_data *q = p->prism;
    pm_shareable_constant_node_t *wrapper = NEW_PM_NODE(shareable_constant, SHAREABLE_CONSTANT, node->location);
    wrapper->write = node;
    wrapper->base.flags = flag;
    return &wrapper->base;
}

/* Reuse Prism's regexp validator, without invoking its Ruby grammar. */
static const pm_regexp_match_t *
p3_regexp(struct parser_params *p, pm_node_t *node, bool captures)
{
    struct parse3_data *q = p->prism;
    const char *name = rb_enc_name(p->enc);
    q->parser->encoding = pm_encoding_find((const uint8_t *)name, (const uint8_t *)name + strlen(name));
    pm_token_type_t previous = q->parser->current.type;
    const pm_list_node_t *last_error = q->parser->error_list.tail;
    q->parser->current.type = captures ? PM_TOKEN_EQUAL_TILDE : PM_TOKEN_EOF;
    q->parser->regexp_match = NULL;
#ifdef RIPPER
    if (node->type == PM_INTERPOLATED_REGULAR_EXPRESSION_NODE) return NULL;
#endif
    if (node->type == PM_INTERPOLATED_REGULAR_EXPRESSION_NODE)
        pm_regexp_parse_interpolated(q->parser, (pm_interpolated_regular_expression_node_t *)node);
    else {
        pm_regular_expression_node_t *regexp = (pm_regular_expression_node_t *)node;
        pm_regexp_offsets_t offsets = {0};
        const uint8_t *raw = (const uint8_t *)RSTRING_PTR(q->source) + regexp->content_loc.start;
        size_t raw_length = regexp->content_loc.length;
        const uint8_t *cooked = pm_string_source(&regexp->unescaped);
        size_t cooked_length = pm_string_length(&regexp->unescaped);
        size_t i = 0, j = 0;
        while (i < raw_length && j < cooked_length) {
            if (raw[i] == '\\' && i + 1 < raw_length &&
                (raw[i + 1] == '\n' || (raw[i + 1] == '\r' && i + 2 < raw_length && raw[i + 2] == '\n'))) {
                i += raw[i + 1] == '\r' ? 3 : 2;
                pm_regexp_offsets_record(q->parser, &offsets, (uint32_t)j,
                                         regexp->content_loc.start + (uint32_t)i, regexp->content_loc.start);
            }
            else if (raw[i] != cooked[j] && raw[i] == '\\' && i + 1 < raw_length && raw[i + 1] == cooked[j]) {
                i += 2;
                j++;
                pm_regexp_offsets_record(q->parser, &offsets, (uint32_t)j,
                                         regexp->content_loc.start + (uint32_t)i, regexp->content_loc.start);
            }
            else {
                i++;
                j++;
            }
        }
        regexp->base.flags |= pm_regexp_parse(q->parser, regexp, &offsets);
    }
    q->parser->current.type = previous;
    const pm_list_node_t *error = q->parser->error_list.head;
    if (last_error) error = last_error->next;
    /* Literal construction has already reported an invalid regexp. */
    if (captures && error) return NULL;
    if (error) {
        const pm_diagnostic_t *diagnostic = (const pm_diagnostic_t *)error;
        const char *message = pm_diagnostic_message(diagnostic);
#ifdef RIPPER
        if (node->type == PM_REGULAR_EXPRESSION_NODE && diagnostic->diag_id == PM_ERR_REGEXP_PARSE_ERROR) {
            const struct p3_regexp_literal *regexp = (const struct p3_regexp_literal *)node;
            rb_parser_string_t string = regexp_string(p, &regexp->node.unescaped, regexp->options);
            rb_encoding *encoding = rb_parser_str_get_encoding(&string);
            rb_encoding *output_encoding = rb_default_internal_encoding();
            if (!output_encoding) output_encoding = rb_default_external_encoding();
            if (encoding == output_encoding) {
                /* Onig preserves the pattern's encoding when its message can quote it directly. */
                parse3_compile_error(p, "%"PRIsVALUE, rb_enc_str_new_cstr(message, encoding));
                return q->parser->regexp_match;
            }
        }
#endif
        parse3_compile_error(p, "%s", message);
    }
    return q->parser->regexp_match;
}

static pm_node_t *
p3_match_write(struct parser_params *p, pm_call_node_t *call, const pm_regexp_match_t *match)
{
    struct parse3_data *q = p->prism;
    pm_match_write_node_t *node = NEW_PM_NODE(match_write, MATCH_WRITE, call->base.location);
    node->call = call;
    for (size_t i = 0; i < match->size; i++) {
        const pm_regexp_capture_t *capture = &match->captures[i];
        p3_value_t name = p3_text_new(q, (const char *)capture->name, capture->length);
        ID id;
        bool duplicate;

        name.token->encoding = p->enc;
        id = p3_text_intern(name);
        if (!rb_is_local_id(id) ||
            (rb_reserved_word(p3_text_ptr(name), (unsigned int)p3_text_size(name)) && !lvar_defined(p, id)))
            continue;
        duplicate = false;
        for (size_t j = 0; j < i; j++) {
            const pm_regexp_capture_t *previous = &match->captures[j];
            if (previous->length == capture->length && memcmp(previous->name, capture->name, capture->length) == 0) {
                duplicate = true;
                break;
            }
        }
        if (duplicate)
            continue;
        pm_node_t *target = assignable(p, id, &capture->location);
        if (target->type == PM_LOCAL_VARIABLE_TARGET_NODE)
            pm_node_list_append(q->arena, &node->targets, target);
    }
    return node->targets.size ? &node->base : &call->base;
}

static pm_node_t *value_expr_check(struct parser_params *p, pm_node_t *node, pm_node_t *void_node);

static void
mark_lvar_used(struct parser_params *p, const pm_local_variable_write_node_t *node)
{
    if (!p || !p->lvtbl->used)
        return;
    const pm_constant_t *constant = pm_parser_constant_at(p->prism->parser, pm_constant_id_index(node->name));
    ID id = rb_check_id_cstr((const char *)pm_constant_start(constant), pm_constant_length(constant), p->enc);
    if (!id)
        return;

    ID *used = NULL;
    if (!dyna_in_block(p) || !dvar_defined_ref(p, id, &used, NULL))
        local_id_ref(p, id, &used);
    if (used) *used |= LVAR_USED;
}

static pm_node_t *
value_expr_check_body(struct parser_params *p, pm_begin_node_t *node, pm_node_t *void_node)
{
    if (!node->rescue_clause)
        return value_expr_check(p, (pm_node_t *)node->statements, void_node);

    pm_node_t *head = value_expr_check(p, (pm_node_t *)node->statements, NULL);
    if (!head && !node->else_clause)
        return NULL;
    if (!void_node)
        void_node = head;
    for (pm_rescue_node_t *clause = node->rescue_clause; clause; clause = clause->subsequent) {
        pm_node_t *vn = value_expr_check(p, (pm_node_t *)clause->statements, NULL);
        if (!vn)
            return NULL;
        if (!void_node)
            void_node = vn;
    }
    if (node->else_clause)
        return value_expr_check(p, (pm_node_t *)node->else_clause, void_node);
    return void_node;
}

/* Preserve value-expression checks using the directly constructed Prism tree. */
static pm_node_t *
value_expr_check(struct parser_params *p, pm_node_t *node, pm_node_t *void_node)
{
    if (!node)
        return NULL;
    switch (node->type) {
      case PM_BEGIN_NODE: {
        pm_begin_node_t *n = (pm_begin_node_t *)node;
        if (n->ensure_clause) {
            if (value_expr_check_body(p, n, NULL))
                return void_node ? void_node : &n->ensure_clause->base;
            return value_expr_check(p, (pm_node_t *)n->ensure_clause->statements, void_node);
        }
        return value_expr_check_body(p, n, void_node);
      }
      case PM_RESCUE_MODIFIER_NODE: {
        /* void only if both children are void */
        pm_rescue_modifier_node_t *rescue = (pm_rescue_modifier_node_t *)node;
        pm_node_t *invalid = value_expr_check(p, rescue->expression, NULL);
        if (!invalid || !value_expr_check(p, rescue->rescue_expression, NULL))
            return NULL;
        return void_node ? void_node : invalid;
      }
      case PM_RETURN_NODE:
      case PM_BREAK_NODE:
      case PM_NEXT_NODE:
      case PM_REDO_NODE:
      case PM_RETRY_NODE:
      case PM_MATCH_REQUIRED_NODE:
        return void_node ? void_node : node;
      case PM_CASE_NODE:
      case PM_CASE_MATCH_NODE: {
        pm_case_node_t *n = (pm_case_node_t *)node;
        for (uint32_t i = 0; i < n->conditions.size; i++) {
            pm_node_t *condition = n->conditions.nodes[i];
            pm_statements_node_t *statements = condition->type == PM_WHEN_NODE
                                                   ? ((pm_when_node_t *)condition)->statements
                                                   : ((pm_in_node_t *)condition)->statements;
            pm_node_t *vn = value_expr_check(p, (pm_node_t *)statements, NULL);
            if (!vn)
                return NULL;
            if (!void_node)
                void_node = vn;
        }
        return value_expr_check(p, (pm_node_t *)n->else_clause, void_node);
      }
      case PM_STATEMENTS_NODE: {
        pm_node_list_t *body = &((pm_statements_node_t *)node)->body;
        if (!body->size)
            return NULL;
        for (uint32_t i = 0; i + 1 < body->size; i++) {
            pm_node_t *vn = value_expr_check(p, body->nodes[i], NULL);
            if (vn) return vn;
        }
        return value_expr_check(p, body->nodes[body->size - 1], void_node);
      }
      case PM_PARENTHESES_NODE:
        return value_expr_check(p, ((pm_parentheses_node_t *)node)->body, void_node);
      case PM_ELSE_NODE:
        return value_expr_check(p, (pm_node_t *)((pm_else_node_t *)node)->statements, void_node);
      case PM_IF_NODE: {
        pm_if_node_t *n = (pm_if_node_t *)node;
        if (!n->subsequent)
            return NULL;
        pm_node_t *left = value_expr_check(p, (pm_node_t *)n->statements, NULL);
        if (!left)
            return NULL;
        return value_expr_check(p, n->subsequent, void_node ? void_node : left);
      }
      case PM_UNLESS_NODE: {
        pm_unless_node_t *n = (pm_unless_node_t *)node;
        if (!n->else_clause)
            return NULL;
        pm_node_t *left = value_expr_check(p, (pm_node_t *)n->statements, NULL);
        if (!left)
            return NULL;
        return value_expr_check(p, (pm_node_t *)n->else_clause, void_node ? void_node : left);
      }
      case PM_LOCAL_VARIABLE_WRITE_NODE:
        mark_lvar_used(p, (pm_local_variable_write_node_t *)node);
        return NULL;
      default:
        return NULL;
    }
}

static int
value_expr(struct parser_params *p, pm_node_t *node)
{
    pm_node_t *void_node = value_expr_check(p, node, NULL);
    if (void_node) {
        const pm_location_t *location = void_node->type == PM_ENSURE_NODE ?
            &((struct parse3_ensure *)void_node)->body_location : &void_node->location;
#ifdef RIPPER
        yyerror1(location, "void value expression");
#else
        rb_code_location_t loc = {
            source_position(p, location->start),
            source_position(p, PM_LOCATION_END(location)),
        };
        parse3_compile_error_at(p, loc.end_pos.lineno, &loc, rb_str_new_cstr("void value expression"));
#endif
        return FALSE;
    }
    return TRUE;
}

static bool
p3_empty_parameters(pm_parameters_node_t *n)
{
    return n && !n->requireds.size && !n->optionals.size && !n->rest && !n->posts.size && !n->keywords.size &&
           !n->keyword_rest && !n->block;
}

static pm_lambda_node_t *
new_lambda_body(struct parser_params *p, pm_node_t *body, const YYLTYPE *opening_loc, const YYLTYPE *closing_loc)
{
    struct parse3_data *q = p->prism;
    pm_location_t opening = *opening_loc, closing = *closing_loc;
    pm_lambda_node_t *n = NEW_PM_NODE(lambda, LAMBDA, p3_join(opening, closing));
    n->body = body;
    if (body->type == PM_STATEMENTS_NODE && !((pm_statements_node_t *)body)->body.size)
        n->body = NULL;
    n->opening_loc = opening;
    n->closing_loc = closing;
    set_body_end(n->body, n->base.location, closing);
    return n;
}

static void
p3_delimiters(struct parse3_data *q, p3_value_t value, pm_location_t *opening, pm_location_t *closing)
{
    if (value.kind == P3_SEQUENCE) {
        *opening = value.sequence->opening;
        *closing = value.sequence->closing;
    }
    else {
        for (struct p3_delimiter *entry = q->delimiters; entry; entry = entry->next) {
            if (entry->node == p3_node(value)) {
                *opening = entry->opening;
                *closing = entry->closing;
                break;
            }
        }
    }
}

static pm_node_t *
p3_take_block(pm_arguments_node_t **arguments)
{
    if (!*arguments || !(*arguments)->arguments.size)
        return NULL;
    pm_node_list_t *list = &(*arguments)->arguments;
    pm_node_t *last = list->nodes[list->size - 1];
    if (last->type != PM_BLOCK_ARGUMENT_NODE)
        return NULL;
    if (!--list->size)
        *arguments = NULL;
    return last;
}

static void
p3_call_arguments(struct parse3_data *q, pm_call_node_t *call)
{
    pm_arguments_node_t *arguments = call->arguments;
    if (!arguments || !arguments->arguments.size)
        return;
    pm_node_list_t *list = &arguments->arguments;
    pm_node_t *last = list->nodes[list->size - 1];
    if (last->type == PM_BLOCK_ARGUMENT_NODE) {
        call->block = last;
        if (--list->size == 0)
            call->arguments = NULL;
        else
            arguments->base.location =
                p3_join(list->nodes[0]->location, list->nodes[list->size - 1]->location);
    }
}

static void
p3_conditional_end(pm_node_t *node, pm_location_t end)
{
    if (!end.length)
        return;
    while (node) {
        if (node->type == PM_IF_NODE) {
            pm_if_node_t *branch = (pm_if_node_t *)node;
            branch->end_keyword_loc = end;
            branch->base.location = p3_join(branch->if_keyword_loc, end);
            node = branch->subsequent;
        }
        else if (node->type == PM_ELSE_NODE) {
            pm_else_node_t *branch = (pm_else_node_t *)node;
            branch->end_keyword_loc = end;
            branch->base.location = p3_join(branch->else_keyword_loc, end);
            break;
        }
        else
            break;
    }
}

static pm_visit_result_t
p3_finalize(const pm_node_t *raw, void *opaque)
{
    pm_node_t *node = (pm_node_t *)raw;
    struct parse3_data *q = opaque;
    switch (node->type) {
      case PM_SYMBOL_NODE: {
        pm_symbol_node_t *symbol = (pm_symbol_node_t *)node;
        const uint8_t *bytes = pm_string_source(&symbol->unescaped);
        size_t length = pm_string_length(&symbol->unescaped);
        rb_encoding *encoding = node->flags & PM_SYMBOL_FLAGS_FORCED_UTF8_ENCODING ? rb_utf8_encoding() :
            node->flags & PM_SYMBOL_FLAGS_FORCED_BINARY_ENCODING ? rb_ascii8bit_encoding() : q->ruby_parser->enc;
        if (rb_enc_str_coderange(rb_enc_str_new((const char *)bytes, length, encoding)) == ENC_CODERANGE_BROKEN)
            parse3_error_at(q->ruby_parser, node->location, "invalid symbol in encoding");
        bool ascii = true;
        for (size_t i = 0; i < length; i++) {
            if (bytes[i] >= 0x80) { ascii = false; break; }
        }
        bool empty_dynamic = false;
        if (length == 0 && symbol->opening_loc.length) {
            uint32_t opening_end = symbol->opening_loc.start + symbol->opening_loc.length;
            pm_location_t closing = symbol->closing_loc;
            const char *source = RSTRING_PTR(q->source);
            if (closing.length == 2 && source[closing.start + 1] == ':')
                empty_dynamic = opening_end == closing.start;
            else
                empty_dynamic = source[opening_end - 1] == '"';
        }
        if (ascii && !empty_dynamic) {
            node->flags &= ~(PM_SYMBOL_FLAGS_FORCED_UTF8_ENCODING | PM_SYMBOL_FLAGS_FORCED_BINARY_ENCODING);
            node->flags |= PM_SYMBOL_FLAGS_FORCED_US_ASCII_ENCODING;
        }
        break;
      }
      case PM_ASSOC_NODE: {
        pm_node_t *key = ((pm_assoc_node_t *)node)->key;
        if (key && key->type == PM_STRING_NODE)
            key->flags = (key->flags | PM_NODE_FLAG_STATIC_LITERAL | PM_STRING_FLAGS_FROZEN);
        break;
      }
      case PM_CALL_TARGET_NODE: {
        pm_call_target_node_t *n = (pm_call_target_node_t *)node;
        const pm_constant_t *name = pm_parser_constant_at(q->parser, pm_constant_id_index(n->name));
        size_t length = pm_constant_length(name);
        if (length && pm_constant_start(name)[length - 1] != '=') {
            p3_value_t setter = p3_text_new(q, (const char *)pm_constant_start(name), length);
            p3_text_cat(q, setter, "=");
            n->name = p3_text_name(q, setter);
        }
        break;
      }
      case PM_PARENTHESES_NODE: {
        pm_parentheses_node_t *n = (pm_parentheses_node_t *)node;
        if (!n->body || n->body->type == PM_STATEMENTS_NODE) {
            pm_statements_node_t *body = (pm_statements_node_t *)n->body;
            if (body && body->body.size > 1)
                node->flags |= PM_PARENTHESES_NODE_FLAGS_MULTIPLE_STATEMENTS;
        }
        break;
      }
      case PM_PARAMETERS_NODE:
      case PM_BLOCK_PARAMETERS_NODE: {
        struct p3_repeated_parameters state = {opaque, {0}};
        pm_visit_child_nodes(node, p3_repeated_parameter, &state);
        if (node->type == PM_PARAMETERS_NODE) {
            pm_parameters_node_t *n = (pm_parameters_node_t *)node;
            pm_location_t loc = {0};
            pm_node_list_t *lists[] = {&n->requireds, &n->optionals, &n->posts, &n->keywords};
            for (size_t i = 0; i < 4; i++)
                for (uint32_t j = 0; j < lists[i]->size; j++)
                    loc = p3_join(loc, lists[i]->nodes[j]->location);
            if (n->rest)
                loc = p3_join(loc, n->rest->location);
            if (n->keyword_rest)
                loc = p3_join(loc, n->keyword_rest->location);
            if (n->block)
                loc = p3_join(loc, n->block->location);
            node->location = loc;
        }
        break;
      }
      case PM_ARGUMENTS_NODE: {
        pm_arguments_node_t *n = (pm_arguments_node_t *)node;
        if (n->arguments.size)
            n->base.location =
                p3_join(n->arguments.nodes[0]->location, n->arguments.nodes[n->arguments.size - 1]->location);
        uint32_t splats = 0;
        for (uint32_t i = 0; i < n->arguments.size; i++) {
            pm_node_t *argument = n->arguments.nodes[i];
            if (argument->type == PM_SPLAT_NODE)
                splats++;
            else if (argument->type == PM_FORWARDING_ARGUMENTS_NODE)
                node->flags |= PM_ARGUMENTS_NODE_FLAGS_CONTAINS_FORWARDING;
            else if (argument->type == PM_KEYWORD_HASH_NODE) {
                node->flags |= PM_ARGUMENTS_NODE_FLAGS_CONTAINS_KEYWORDS;
                pm_node_list_t *elements = &((pm_keyword_hash_node_t *)argument)->elements;
                for (uint32_t j = 0; j < elements->size; j++)
                    if (elements->nodes[j]->type == PM_ASSOC_SPLAT_NODE)
                        node->flags |= PM_ARGUMENTS_NODE_FLAGS_CONTAINS_KEYWORD_SPLAT;
            }
        }
        if (splats)
            node->flags |= PM_ARGUMENTS_NODE_FLAGS_CONTAINS_SPLAT;
        if (splats > 1)
            node->flags |= PM_ARGUMENTS_NODE_FLAGS_CONTAINS_MULTIPLE_SPLATS;
        break;
      }
      case PM_ARRAY_NODE: {
        pm_node_list_t *elements = &((pm_array_node_t *)node)->elements;
        for (uint32_t i = 0; i < elements->size; i++)
            if (elements->nodes[i]->type == PM_SPLAT_NODE)
                node->flags |= PM_ARRAY_NODE_FLAGS_CONTAINS_SPLAT;
        break;
      }
      case PM_STATEMENTS_NODE: {
        pm_node_list_t *body = &((pm_statements_node_t *)node)->body;
        for (uint32_t i = 0; i < body->size; i++)
            if (body->nodes[i]->type == PM_PRE_EXECUTION_NODE)
                node->flags |= PM_STATEMENTS_FLAGS_CONTAINS_PRE_EXECUTION;
        break;
      }
      case PM_INTERPOLATED_STRING_NODE:
      case PM_INTERPOLATED_SYMBOL_NODE:
      case PM_INTERPOLATED_X_STRING_NODE:
      case PM_INTERPOLATED_REGULAR_EXPRESSION_NODE:
      case PM_INTERPOLATED_MATCH_LAST_LINE_NODE: {
        pm_interpolated_string_node_t *n = (pm_interpolated_string_node_t *)node;
        bool heredoc =
            n->opening_loc.length >= 2 && memcmp(RSTRING_PTR(q->source) + n->opening_loc.start, "<<", 2) == 0;
        pm_visit_child_nodes(node, p3_finalize, opaque);
        bool dedented = heredoc && (node->flags & PM_INTERPOLATED_STRING_NODE_FLAGS_DEDENTED);
        if (node->type == PM_INTERPOLATED_X_STRING_NODE && heredoc) {
            if (dedented)
                heredoc_dedent_discard_empty_parts(q, &n->parts);
            return PM_VISIT_SKIP;
        }
        bool literal = true;
        pm_node_flags_t flags = 0;
        if (q->ruby_parser->frozen_string_literal == 1)
            flags = PM_INTERPOLATED_STRING_NODE_FLAGS_FROZEN;
        else if (q->ruby_parser->frozen_string_literal == 0)
            flags = PM_INTERPOLATED_STRING_NODE_FLAGS_MUTABLE;
        for (uint32_t i = 0; i < n->parts.size; i++) {
            pm_node_t *part = n->parts.nodes[i];
            if (part->type == PM_STRING_NODE) {
                if (!(part->flags & PM_STRING_FLAGS_FROZEN))
                    literal = false;
                part->flags |= PM_NODE_FLAG_STATIC_LITERAL | PM_STRING_FLAGS_FROZEN;
                if (node->type == PM_INTERPOLATED_STRING_NODE)
                    part->flags &= ~PM_STRING_FLAGS_MUTABLE;
            }
            else if (part->type == PM_INTERPOLATED_STRING_NODE) {
                if (!(part->flags & PM_NODE_FLAG_STATIC_LITERAL)) {
                    literal = false;
                    flags = 0;
                }
            }
            else if (part->type == PM_EMBEDDED_STATEMENTS_NODE) {
                pm_statements_node_t *statements = ((pm_embedded_statements_node_t *)part)->statements;
                pm_node_t *value =
                    statements && statements->body.size == 1 ? statements->body.nodes[0] : NULL;
                if (value && value->type == PM_STRING_NODE) {
                    value->flags = (value->flags | PM_NODE_FLAG_STATIC_LITERAL | PM_STRING_FLAGS_FROZEN) & ~PM_STRING_FLAGS_MUTABLE;
                    if (literal)
                        flags = PM_INTERPOLATED_STRING_NODE_FLAGS_MUTABLE;
                }
                else if (value && value->type == PM_INTERPOLATED_STRING_NODE &&
                         (value->flags & PM_NODE_FLAG_STATIC_LITERAL)) {
                    if (literal)
                        flags = PM_INTERPOLATED_STRING_NODE_FLAGS_MUTABLE;
                }
                else {
                    literal = false;
                    flags = 0;
                }
            }
            else {
                literal = false;
                flags = 0;
            }
        }
        if (node->type == PM_INTERPOLATED_STRING_NODE) {
            node->flags &= ~(PM_NODE_FLAG_STATIC_LITERAL | PM_INTERPOLATED_STRING_NODE_FLAGS_FROZEN |
                             PM_INTERPOLATED_STRING_NODE_FLAGS_MUTABLE);
            node->flags |= flags;
            if (literal)
                node->flags |= PM_NODE_FLAG_STATIC_LITERAL;
            /* Dedented fragments still participate in computing the flags. */
            if (dedented)
                heredoc_dedent_discard_empty_parts(q, &n->parts);
        }
        return PM_VISIT_SKIP;
      }
      default:
        break;
    }
    return PM_VISIT_DESCEND;
}

/* The compiler relies on common node flags even though the text AST dump
 * omits them. Compute container flags after their children have been finished. */
static bool
static_element_p(const pm_node_t *node)
{
    return node && (node->flags & PM_NODE_FLAG_STATIC_LITERAL) &&
        node->type != PM_ARRAY_NODE && node->type != PM_HASH_NODE && node->type != PM_RANGE_NODE;
}

static pm_visit_result_t
parse3_literal_flags(const pm_node_t *raw, void *opaque)
{
    pm_node_t *node = (pm_node_t *)raw;
    pm_visit_child_nodes(node, parse3_literal_flags, opaque);
    switch (node->type) {
      case PM_SYMBOL_NODE:
        node->flags |= PM_NODE_FLAG_STATIC_LITERAL;
        break;
      case PM_ARRAY_NODE:
      case PM_HASH_NODE: {
        const pm_node_list_t *elements = node->type == PM_ARRAY_NODE ?
            &((pm_array_node_t *)node)->elements : &((pm_hash_node_t *)node)->elements;
        bool literal = true;
        for (uint32_t i = 0; i < elements->size; i++) {
            if (!static_element_p(elements->nodes[i])) literal = false;
        }
        if (literal) node->flags |= PM_NODE_FLAG_STATIC_LITERAL;
        break;
      }
      case PM_ASSOC_NODE: {
        const pm_assoc_node_t *assoc = (const pm_assoc_node_t *)node;
        if (static_element_p(assoc->key) && static_element_p(assoc->value))
            node->flags |= PM_NODE_FLAG_STATIC_LITERAL;
        break;
      }
      case PM_RANGE_NODE: {
        const pm_range_node_t *range = (const pm_range_node_t *)node;
        if ((!range->left || range->left->type == PM_NIL_NODE || range->left->type == PM_INTEGER_NODE) &&
            (!range->right || range->right->type == PM_NIL_NODE || range->right->type == PM_INTEGER_NODE))
            node->flags |= PM_NODE_FLAG_STATIC_LITERAL;
        break;
      }
      default:
        break;
    }
    return PM_VISIT_SKIP;
}


static pm_node_t *
new_no_keywords(struct parser_params *p, const YYLTYPE *location, const YYLTYPE *operator, const YYLTYPE *keyword)
{
    struct parse3_data *q = p->prism;
    pm_no_keywords_parameter_node_t *node = NEW_PM_NODE(no_keywords_parameter, NO_KEYWORDS_PARAMETER, *location);
    node->operator_loc = *operator;
    node->keyword_loc = *keyword;
    return &node->base;
}

static pm_node_t *
new_required_arg(struct parser_params *p, ID id, const YYLTYPE *location)
{
    if (!id) return NULL;
    struct parse3_data *q = p->prism;
    pm_required_parameter_node_t *node = NEW_PM_NODE(required_parameter, REQUIRED_PARAMETER, *location);
    node->name = p3_name(q, id);
    return &node->base;
}

static pm_node_t *
new_block_local(struct parser_params *p, ID id, const YYLTYPE *location)
{
    if (!id) return NULL;
    struct parse3_data *q = p->prism;
    pm_block_local_variable_node_t *node = NEW_PM_NODE(block_local_variable, BLOCK_LOCAL_VARIABLE, *location);
    node->name = p3_name(q, id);
    return &node->base;
}

static pm_node_t *
new_label(struct parser_params *p, ID id, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_symbol_node_t *node = NEW_PM_NODE(symbol, SYMBOL, loc);
    const char *name = rb_id2name(id);
    size_t length = strlen(name);
    pm_string_init(&node->unescaped, pm_arena_memdup(q->arena, name, length, 1), length);
    node->content_loc = (pm_location_t){loc.start, loc.length - 1};
    node->closing_loc = (pm_location_t){loc.start + loc.length - 1, 1};
    return &node->base;
}

static pm_node_t *
new_pinned_variable(struct parser_params *p, ID id, const YYLTYPE *location,
                    const YYLTYPE *operator, const YYLTYPE *name_location)
{
    struct parse3_data *q = p->prism;
    pm_pinned_variable_node_t *node = NEW_PM_NODE(pinned_variable, PINNED_VARIABLE, *location);
    node->variable = gettable(p, id, name_location);
    if (!node->variable) node->variable = NEW_ERROR(name_location);
    node->operator_loc = *operator;
    return &node->base;
}

static pm_node_t *
new_vcall(struct parser_params *p, ID id, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_call_node_t *call = NEW_PM_NODE(call, CALL, *location);
    call->name = p3_name(q, id);
    call->message_loc = *location;
    call->base.flags = PM_CALL_NODE_FLAGS_VARIABLE_CALL | PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY;
    return &call->base;
}

static pm_node_t *
p3_new_statements(struct parser_params *p, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    struct parse3_statements *n = (struct parse3_statements *)
        p3_alloc(q, PM_STATEMENTS_NODE, sizeof(*n), (pm_location_t){0});
    n->statement_location = *location;
    return &n->node.base;
}

static pm_node_t *
p3_new_program(struct parser_params *p, pm_node_t *statements_value, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_statements_node_t *stmts = (pm_statements_node_t *)statements_value;
    pm_program_node_t *n = NEW_PM_NODE(program, PROGRAM, statements_value ? statements_value->location : (pm_location_t){0});
    n->statements = stmts;
    return (pm_node_t *)n;
}

static struct p3_sequence *
new_list(struct parser_params *p, const YYLTYPE *location)
{
    p3_value_t list = p3_values(p, 0);
    list.sequence->nodes_only = true;
    return p3_to_sequence(list);
}

static struct p3_sequence *
new_list_with_item(struct parser_params *p, pm_node_t *item)
{
    return p3_to_sequence(p3_values(p, 1, p3_from_node(item)));
}

static pm_node_t *
new_block_pass(struct parser_params *p, pm_node_t *expression, const YYLTYPE *operator, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_block_argument_node_t *node = NEW_PM_NODE(block_argument, BLOCK_ARGUMENT, *location);
    node->expression = expression;
    node->operator_loc = *operator;
    return &node->base;
}

static struct p3_sequence *
args_add_block(struct parser_params *p, struct p3_sequence *arguments, pm_node_t *block, const YYLTYPE *location)
{
    if (block) p3_sequence_push(p, p3_from_sequence(arguments), p3_from_node(block));
    return arguments;
}

static struct p3_sequence *
arg_paren(struct parser_params *p, p3_value_t arguments, const YYLTYPE *location, const YYLTYPE *opening_loc,
          const YYLTYPE *closing_loc)
{
    p3_value_t args = p3_sequence_p(arguments) ? arguments
                   : p3_none_p(arguments)     ? p3_values(p, 0)
                                             : p3_values(p, 1, arguments);
    pm_location_t opening = *opening_loc, closing = *closing_loc;
    args.sequence->opening = opening;
    args.sequence->closing = closing;
    return p3_to_sequence(args);
}

static pm_call_node_t *
new_fcall(struct parser_params *p, ID name_value, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_call_node_t *n = NEW_PM_NODE(call, CALL, *location);
    n->name = p3_name(q, name_value);
    n->message_loc = n->base.location;
    n->base.flags = PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY;
    return n;
}

static pm_node_t *
method_add_arg(struct parser_params *p, pm_node_t *call, struct p3_sequence *arguments_value, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_call_node_t *n = (pm_call_node_t *)call;
    n->arguments = p3_args(q, p3_from_sequence(arguments_value));
    p3_call_arguments(q, n);
    n->base.location = loc;
    p3_delimiters(q, p3_from_sequence(arguments_value), &n->opening_loc, &n->closing_loc);
    n->base.location = p3_join(
        n->receiver ? n->receiver->location : n->message_loc,
        p3_join(n->message_loc,
                p3_join(n->closing_loc,
                        p3_join(n->block ? n->block->location : (pm_location_t){0},
                                n->arguments ? n->arguments->base.location : (pm_location_t){0}))));
    return call;
}

static pm_node_t *
new_capture_pattern(struct parser_params *p, pm_node_t *value, pm_node_t *target, const YYLTYPE *op_loc, const YYLTYPE *loc)
{
    struct parse3_data *q = p->prism;
    pm_capture_pattern_node_t *node = NEW_PM_NODE(capture_pattern, CAPTURE_PATTERN, *loc);
    node->value = value;
    node->target = (pm_local_variable_target_node_t *)target;
    node->operator_loc = *op_loc;
    return &node->base;
}

static pm_node_t *
new_alt_pattern(struct parser_params *p, pm_node_t *left, pm_node_t *right, const YYLTYPE *operator, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_alternation_pattern_node_t *node = NEW_PM_NODE(alternation_pattern, ALTERNATION_PATTERN, *location);
    node->left = left;
    node->right = right;
    node->operator_loc = *operator;
    return &node->base;
}

static pm_node_t *
new_const_ref(struct parser_params *p, enum p3_const_ref_kind kind, pm_node_t *parent, ID name,
              const YYLTYPE *location, const YYLTYPE *delimiter, const YYLTYPE *name_location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    bool path = (kind == P3_TOP_CONST_REF) || (kind == P3_TOP_CONST_FIELD) || (kind == P3_CONST_PATH_REF) || (kind == P3_CONST_PATH_FIELD);
    bool target = (kind == P3_TOP_CONST_FIELD) || (kind == P3_CONST_PATH_FIELD);
    if (!path)
        return gettable(p, name, name_location);
    pm_constant_path_node_t *n = NEW_PM_NODE(constant_path, CONSTANT_PATH, loc);
    n->parent = parent;
    n->name = p3_name(q, name);
    n->name_loc = *name_location;
    n->delimiter_loc = optional_location(delimiter);
    n->base.location = p3_join(n->parent ? n->parent->location : n->delimiter_loc, n->name_loc);
    if (target && !rb_is_const_id(name)) {
        pm_call_target_node_t *call = NEW_PM_NODE(call_target, CALL_TARGET, n->base.location);
        call->receiver = n->parent;
        call->name = n->name;
        call->message_loc = n->name_loc;
        call->call_operator_loc = n->delimiter_loc;
        if (call->receiver && call->receiver->type == PM_SELF_NODE)
            call->base.flags |= PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY;
        return &call->base;
    }
    if (target)
        n->base.type = PM_CONSTANT_PATH_TARGET_NODE;
    return &n->base;
}

static pm_node_t *
new_call(struct parser_params *p, pm_node_t *receiver, ID operator, ID name, struct p3_sequence *arguments,
         const YYLTYPE *location, const YYLTYPE *operator_location, const YYLTYPE *name_location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_call_node_t *n = p3_call(q, receiver, name ? name : idCall, p3_from_sequence(arguments), loc);
    n->message_loc = optional_location(name_location);
    n->call_operator_loc = *operator_location;
    if (operator == idANDDOT)
        n->base.flags |= PM_CALL_NODE_FLAGS_SAFE_NAVIGATION;
    if (n->message_loc.length)
        n->base.location = p3_join(
            n->receiver ? n->receiver->location : n->message_loc,
            p3_join(n->message_loc,
                    p3_join(n->closing_loc,
                            p3_join(n->arguments ? n->arguments->base.location : (pm_location_t){0},
                                    n->block ? n->block->location : (pm_location_t){0}))));
    return &n->base;
}

static pm_node_t *
new_field(struct parser_params *p, pm_node_t *receiver_value, ID operator, ID name_value,
          const YYLTYPE *location, const YYLTYPE *operator_location, const YYLTYPE *name_location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_call_target_node_t *n = NEW_PM_NODE(call_target, CALL_TARGET, loc);
    n->receiver = receiver_value;
    n->name = p3_name(q, name_value);
    n->message_loc = *name_location;
    n->call_operator_loc = *operator_location;
    if (n->receiver && n->receiver->type == PM_SELF_NODE)
        n->base.flags |= PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY;
    if (operator == idANDDOT)
        n->base.flags |= PM_CALL_NODE_FLAGS_SAFE_NAVIGATION;
    return (pm_node_t *)n;
}

static void
aryset_check(struct parser_params *p, pm_arguments_node_t *args, const YYLTYPE *loc)
{
    if (args) {
        for (uint32_t i = 0; i < args->arguments.size; i++) {
            pm_node_type_t type = args->arguments.nodes[i]->type;
            if (type == PM_BLOCK_ARGUMENT_NODE || type == PM_KEYWORD_HASH_NODE)
                yyerror1(loc, type == PM_BLOCK_ARGUMENT_NODE ?
                         "block arg given in index assignment" : "keyword arg given in index assignment");
        }
    }
}

static pm_node_t *
new_aref(struct parser_params *p, enum p3_aref_kind kind, pm_node_t *receiver, struct p3_sequence *arguments,
         const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_location_t left = *opening, right = *closing;
    if (kind == P3_AREF_FIELD) {
        pm_index_target_node_t *n = NEW_PM_NODE(index_target, INDEX_TARGET, loc);
        n->receiver = receiver;
        n->arguments = p3_args(q, p3_from_sequence(arguments));
        aryset_check(p, n->arguments, location);
        n->opening_loc = left;
        n->closing_loc = right;
        n->base.flags |= PM_CALL_NODE_FLAGS_ATTRIBUTE_WRITE;
        if (receiver && receiver->type == PM_SELF_NODE)
            n->base.flags |= PM_CALL_NODE_FLAGS_IGNORE_VISIBILITY;
        return (pm_node_t *)n;
    }
    pm_call_node_t *n = p3_call(q, receiver, idAREF, p3_from_sequence(arguments), loc);
    n->opening_loc = left;
    n->closing_loc = right;
    n->message_loc = p3_join(left, right);
    return (pm_node_t *)n;
}

static pm_node_t *
new_splat(struct parser_params *p, pm_node_t *value, const YYLTYPE *location, const YYLTYPE *operator)
{
    struct parse3_data *q = p->prism;
    pm_splat_node_t *node = NEW_PM_NODE(splat, SPLAT, *location);
    node->operator_loc = *operator;
    node->expression = value;
    return &node->base;
}

static struct p3_sequence *
args_add_star(struct parser_params *p, p3_value_t list_value, pm_node_t *value, const YYLTYPE *location,
              const YYLTYPE *operator)
{
    struct parse3_data *q = p->prism;
    p3_value_t list = list_value;
    if (!p3_sequence_p(list))
        list = p3_values(p, 1, list);
    pm_splat_node_t *n = NEW_PM_NODE(splat, SPLAT, node_location(value));
    n->expression = value;
    n->operator_loc = *operator;
    n->base.location = p3_join(n->operator_loc, n->base.location);
    p3_sequence_push(p, list, P3_WRAP(n));
    return p3_to_sequence(list);
}

static struct p3_sequence *
mlhs_add_post(struct parser_params *p, struct p3_sequence *head, struct p3_sequence *post, const YYLTYPE *location)
{
    p3_value_t list = p3_sequence_dup(p, p3_from_sequence(head));
    p3_sequence_concat(p, list, p3_from_sequence(post));
    return p3_to_sequence(list);
}

static pm_node_t *
new_mlhs_paren(struct parser_params *p, p3_value_t elements, const YYLTYPE *location, const YYLTYPE *opening,
               const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_multi_target_node_t *n = (pm_multi_target_node_t *)p3_multi_target(q, elements, loc);
    n->lparen_loc = *opening;
    n->rparen_loc = *closing;
    return (pm_node_t *)n;
}

static struct p3_sequence *
new_mrhs(struct parser_params *p, struct p3_sequence *elements, const YYLTYPE *location)
{
    return elements;
}

static pm_node_t *
new_args_forward(struct parser_params *p, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    return (pm_node_t *)(NEW_PM_NODE(forwarding_arguments, FORWARDING_ARGUMENTS, loc));
}

static pm_node_t *
new_array(struct parser_params *p, struct p3_sequence *elements_value, const YYLTYPE *location, const YYLTYPE *opening,
          const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_array_node_t *n = NEW_PM_NODE(array, ARRAY, loc);
    n->elements = p3_list(q, p3_from_sequence(elements_value));
    n->opening_loc = *opening;
    n->closing_loc = *closing;
    if (n->opening_loc.length && n->closing_loc.length)
        n->base.location = p3_join(n->opening_loc, n->closing_loc);
    return (pm_node_t *)n;
}

static pm_node_t *
new_assoc(struct parser_params *p, pm_node_t *key_value, pm_node_t *value_value, const YYLTYPE *operator, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_assoc_node_t *n = NEW_PM_NODE(assoc, ASSOC, loc);
    n->operator_loc = optional_location(operator);
    n->key = n->operator_loc.length ? key_value : p3_label(q, key_value, loc);
    n->value = value_value;
    if (!n->value && n->key->type == PM_SYMBOL_NODE) {
        pm_symbol_node_t *key = (pm_symbol_node_t *)n->key;
        ID id = rb_intern3((const char *)pm_string_source(&key->unescaped),
                           pm_string_length(&key->unescaped), p->enc);
        pm_implicit_node_t *implicit = NEW_PM_NODE(implicit, IMPLICIT, key->base.location);
        implicit->value = gettable(p, id, &key->content_loc);
        if (!implicit->value) implicit->value = NEW_ERROR(&key->content_loc);
        implicit->value->location = key->base.location;
        n->value = &implicit->base;
    }
    n->base.location = p3_join(n->key->location, n->value ? n->value->location : loc);
    return (pm_node_t *)n;
}

static pm_node_t *
new_assoc_splat(struct parser_params *p, pm_node_t *value_value, const YYLTYPE *location, const YYLTYPE *operator)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_assoc_splat_node_t *n = NEW_PM_NODE(assoc_splat, ASSOC_SPLAT, loc);
    n->value = value_value;
    n->operator_loc = *operator;
    return (pm_node_t *)n;
}

static int
parse3_node_line(struct parser_params *p, const pm_node_t *node)
{
    return pm_line_offset_list_line_column(&p->prism->parser->line_offsets, node->location.start, p->prism->options->line).line;
}


static pm_node_t *
new_range(struct parser_params *p, enum p3_dot2_kind kind, pm_node_t *left, pm_node_t *right, const YYLTYPE *location,
          const YYLTYPE *operator)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_range_node_t *n = NEW_PM_NODE(range, RANGE, loc);
    n->left = left;
    n->right = right;
    n->operator_loc = *operator;
    n->base.location =
        p3_join(n->operator_loc, p3_join(n->left ? n->left->location : (pm_location_t){0},
                                         n->right ? n->right->location : (pm_location_t){0}));
    if (kind == P3_DOT3)
        n->base.flags |= PM_RANGE_FLAGS_EXCLUDE_END;
    return (pm_node_t *)n;
}

static void
set_args_parentheses(struct parser_params *p, pm_parameters_node_t *parameters, const YYLTYPE *opening,
                     const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    struct p3_delimiter *entry = PM_ARENA_ALLOC(q->arena, struct p3_delimiter);
    *entry = (struct p3_delimiter){&parameters->base, *opening, *closing, q->delimiters};
    q->delimiters = entry;
}

static pm_node_t *
new_paren(struct parser_params *p, pm_node_t *body_value, const YYLTYPE *location, const YYLTYPE *opening,
          const YYLTYPE *closing, bool transparent)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_node_t *body = body_value;
    struct parse3_parentheses *parens = (struct parse3_parentheses *)
        p3_alloc(q, PM_PARENTHESES_NODE, sizeof(*parens), loc);
    pm_parentheses_node_t *n = &parens->node;
    parens->statement_location = transparent ? ((struct parse3_statements *)body)->statement_location : loc;
    n->body = body && body->type == PM_STATEMENTS_NODE ? (pm_node_t *)p3_statements(q, p3_from_node(body_value)) : body;
    if (body && body->type == PM_STATEMENTS_NODE) {
        struct parse3_statements *statements = (struct parse3_statements *)body;
        if (statements->body.size > 1 || statements->trailing_semicolon ||
            (body->flags & PM_STATEMENTS_FLAGS_LEADING_SEMICOLON))
            n->base.flags |= PM_PARENTHESES_NODE_FLAGS_MULTIPLE_STATEMENTS;
    }
    n->opening_loc = *opening;
    n->closing_loc = *closing;
    return (pm_node_t *)n;
}

static pm_node_t *
new_string_content(struct parser_params *p, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    return (pm_node_t *)(NEW_PM_NODE(interpolated_string, INTERPOLATED_STRING, *location));
}

static pm_node_t *
string_append(struct parser_params *p, pm_node_t *string, pm_node_t *part_value, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_interpolated_string_node_t *n = (pm_interpolated_string_node_t *)string;
    pm_node_t *part = part_value;
    if (part) {
        if (part->type == PM_INTERPOLATED_STRING_NODE &&
            !((pm_interpolated_string_node_t *)part)->opening_loc.length &&
            !((pm_interpolated_string_node_t *)part)->closing_loc.length) {
            pm_node_list_t *parts = &((pm_interpolated_string_node_t *)part)->parts;
            for (uint32_t i = 0; i < parts->size; i++)
                pm_node_list_append(q->arena, &n->parts, parts->nodes[i]);
        }
        else
            pm_node_list_append(q->arena, &n->parts, part);
        n->base.location = p3_join(n->base.location, part->location);
    }
    return string;
}

static pm_node_t *
new_string_literal(struct parser_params *p, enum p3_string_literal_kind kind, pm_node_t *parts_value, int options, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_interpolated_string_node_t *parts = (pm_interpolated_string_node_t *)parts_value;
    pm_location_t opening = {0}, closing = {0};
    pm_node_t *result;
    if (!parts)
        parts = NEW_PM_NODE(interpolated_string, INTERPOLATED_STRING, loc);
    parts->base.location = loc;
    p3_string_bounds(q, &parts->base, &opening, &closing);
    bool heredoc = opening.length >= 2 && memcmp(RSTRING_PTR(q->source) + opening.start, "<<", 2) == 0;
    bool squiggly = heredoc && opening.length >= 3 && RSTRING_PTR(q->source)[opening.start + 2] == '~';
    bool plain = true;
    size_t size = 0;
    pm_node_flags_t encoding_flags = 0;
    for (uint32_t i = 0; i < parts->parts.size; i++) {
        pm_node_t *part = parts->parts.nodes[i];
        if (part->type != PM_STRING_NODE) {
            plain = false;
            break;
        }
        if (i) {
            pm_location_t previous = parts->parts.nodes[i - 1]->location;
            if (previous.start + previous.length != part->location.start)
                plain = false;
        }
        size += pm_string_length(&((pm_string_node_t *)part)->unescaped);
        encoding_flags |=
            part->flags & (PM_STRING_FLAGS_FORCED_UTF8_ENCODING | PM_STRING_FLAGS_FORCED_BINARY_ENCODING);
    }
    if (squiggly &&
        (parts->parts.size > 1 || (parts->base.flags & PM_INTERPOLATED_STRING_NODE_FLAGS_DEDENTED)))
        plain = false;
    if (plain) {
        pm_string_t value = {0};
        pm_location_t content = {(heredoc || (kind == P3_STRING_LITERAL)) && closing.length
                                     ? closing.start
                                     : opening.start + opening.length,
                                 0};
        if (parts->parts.size) {
            pm_string_node_t *first = (pm_string_node_t *)parts->parts.nodes[0];
            value = first->unescaped;
            content =
                p3_join(first->content_loc,
                        ((pm_string_node_t *)parts->parts.nodes[parts->parts.size - 1])->content_loc);
            if (parts->parts.size > 1) {
                uint8_t *bytes = pm_arena_alloc(q->arena, size + 1, 1);
                size_t offset = 0;
                for (uint32_t i = 0; i < parts->parts.size; i++) {
                    pm_string_t *part = &((pm_string_node_t *)parts->parts.nodes[i])->unescaped;
                    memcpy(bytes + offset, pm_string_source(part), pm_string_length(part));
                    offset += pm_string_length(part);
                }
                bytes[size] = 0;
                pm_string_init(&value, bytes, size);
            }
        }
        pm_string_node_t *n;
        if (kind == P3_REGEXP_LITERAL) {
            struct p3_regexp_literal *regexp = (struct p3_regexp_literal *)p3_alloc(q, PM_STRING_NODE, sizeof(*regexp), loc);
#ifdef RIPPER
            regexp->options = options;
#endif
            n = &regexp->node;
        }
        else {
            n = NEW_PM_NODE(string, STRING, loc);
        }
        n->opening_loc = opening;
        n->closing_loc = closing;
        n->content_loc = content;
        if (kind == P3_DYNA_SYMBOL && !parts->parts.size &&
            closing.length == 2 && RSTRING_PTR(q->source)[closing.start + 1] == ':')
            n->content_loc = (pm_location_t){0};
        n->unescaped = value;
        if (!(kind == P3_REGEXP_LITERAL))
            n->base.flags |= encoding_flags;
        if (kind == P3_XSTRING_LITERAL)
            n->base.type = PM_X_STRING_NODE;
        if (kind == P3_REGEXP_LITERAL)
            n->base.type = PM_REGULAR_EXPRESSION_NODE;
        if (kind == P3_DYNA_SYMBOL)
            n->base.type = PM_SYMBOL_NODE;
        result = &n->base;
    }
    else {
        parts->opening_loc = opening;
        parts->closing_loc = closing;
        if (kind == P3_XSTRING_LITERAL)
            parts->base.type = PM_INTERPOLATED_X_STRING_NODE;
        if (kind == P3_REGEXP_LITERAL) {
            parts->base.type = PM_INTERPOLATED_REGULAR_EXPRESSION_NODE;
            /* As in Prism, the first literal fragment of a regexp in
             * US-ASCII source is binary, including when it is ASCII only. */
            if (p->enc == rb_usascii_encoding() && parts->parts.size &&
                parts->parts.nodes[0]->type == PM_STRING_NODE)
                parts->parts.nodes[0]->flags |= PM_STRING_FLAGS_FORCED_BINARY_ENCODING;
        }
        if (kind == P3_DYNA_SYMBOL)
            parts->base.type = PM_INTERPOLATED_SYMBOL_NODE;
        result = &parts->base;
    }
    if (kind == P3_REGEXP_LITERAL) {
        if (options & RE_ONIG_OPTION_IGNORECASE)
            result->flags |= PM_REGULAR_EXPRESSION_FLAGS_IGNORE_CASE;
        if (options & RE_ONIG_OPTION_MULTILINE)
            result->flags |= PM_REGULAR_EXPRESSION_FLAGS_MULTI_LINE;
        if (options & RE_ONIG_OPTION_EXTEND)
            result->flags |= PM_REGULAR_EXPRESSION_FLAGS_EXTENDED;
        if (options & RE_OPTION_ONCE)
            result->flags |= PM_REGULAR_EXPRESSION_FLAGS_ONCE;
        /* The encoding index retains the last non-'n' suffix. */
        switch (RE_OPTION_ENCODING_NONE(options) ? 'n' : RE_OPTION_ENCODING_IDX(options)) {
          case 'n':
            result->flags |= PM_REGULAR_EXPRESSION_FLAGS_ASCII_8BIT;
            break;
          case 'u':
            result->flags |= PM_REGULAR_EXPRESSION_FLAGS_UTF_8;
            break;
          case 'e':
            result->flags |= PM_REGULAR_EXPRESSION_FLAGS_EUC_JP;
            break;
          case 's':
            result->flags |= PM_REGULAR_EXPRESSION_FLAGS_WINDOWS_31J;
            break;
        }
    }
    else if (result->type == PM_STRING_NODE)
        p3_literal_string_flags(p, result);
    else if (result->type == PM_SYMBOL_NODE)
        result->flags |= PM_NODE_FLAG_STATIC_LITERAL;
    if (opening.length && closing.length)
        result->location = heredoc ? opening : p3_join(opening, closing);
    if (result->type == PM_REGULAR_EXPRESSION_NODE ||
        result->type == PM_INTERPOLATED_REGULAR_EXPRESSION_NODE) {
        const pm_list_node_t *last_error = q->parser->error_list.tail;
        p3_regexp(p, result, false);
        bool validate = last_error == q->parser->error_list.tail;
#ifdef RIPPER
        if (!validate) {
            const pm_list_node_t *error = last_error ? last_error->next : q->parser->error_list.head;
            /* parse.y still compiles after reporting an encoding option mismatch. */
            validate = ((const pm_diagnostic_t *)error)->diag_id == PM_ERR_REGEXP_ENCODING_OPTION_MISMATCH;
        }
#endif
        if (result->type == PM_REGULAR_EXPRESSION_NODE && validate) {
            struct p3_regexp_literal *regexp = (struct p3_regexp_literal *)result;
            VALUE MAYBE_UNUSED(re) = reg_compile(p, &regexp->node.unescaped, options);
#ifndef RIPPER
            regexp->onig_error = NIL_P(re);
#endif
        }
    }
    return (pm_node_t *)result;
}

static pm_node_t *
new_symbol(struct parser_params *p, ID name_value, const YYLTYPE *location, const YYLTYPE *opening,
           const YYLTYPE *name_location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    const char *name = rb_id2name(name_value);
    if (!name) return (pm_node_t *)NEW_PM_NODE(error_recovery, ERROR_RECOVERY, loc);
    pm_symbol_node_t *n = NEW_PM_NODE(symbol, SYMBOL, loc);
    size_t length = strlen(name);
    pm_string_init(&n->unescaped, pm_arena_memdup(q->arena, name, length, 1), length);
    n->content_loc = *name_location;
    n->opening_loc = optional_location(opening);
    return &n->base;
}

static pm_node_t *
new_embexpr(struct parser_params *p, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *opening,
            const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_embedded_statements_node_t *n = NEW_PM_NODE(embedded_statements, EMBEDDED_STATEMENTS, loc);
    n->statements = p3_statements(q, p3_from_node(body));
    if (n->statements && n->statements->body.size == 1) {
        n->statements->body.nodes[0]->flags &= ~PM_NODE_FLAG_NEWLINE;
    }
    n->opening_loc = *opening;
    n->closing_loc = *closing;
    return (pm_node_t *)n;
}

static pm_node_t *
new_dvar(struct parser_params *p, pm_node_t *variable, const YYLTYPE *location, const YYLTYPE *operator)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_embedded_variable_node_t *n = NEW_PM_NODE(embedded_variable, EMBEDDED_VARIABLE, loc);
    n->variable = variable;
    n->operator_loc = *operator;
    return (pm_node_t *)n;
}

static struct p3_sequence *
p3_word_list_append(struct parser_params *p, enum p3_words_add_kind kind, struct p3_sequence *words, pm_node_t *word, const YYLTYPE *location)
{
    if (word && word->type == PM_INTERPOLATED_STRING_NODE) {
        pm_interpolated_string_node_t *parts = (pm_interpolated_string_node_t *)word;
        if (parts->parts.size == 1 && parts->parts.nodes[0]->type == PM_STRING_NODE)
            word = parts->parts.nodes[0];
    }
    if (word && word->type == PM_STRING_NODE) {
        pm_string_t *string = &((pm_string_node_t *)word)->unescaped;
        bool ascii = true;
        for (size_t i = 0; i < pm_string_length(string); i++)
            if (pm_string_source(string)[i] >= 128) {
                ascii = false;
                break;
            }
        if (ascii)
            word->flags &=
                ~(PM_STRING_FLAGS_FORCED_UTF8_ENCODING | PM_STRING_FLAGS_FORCED_BINARY_ENCODING);
    }
    if (((kind == P3_SYMBOLS_ADD) || (kind == P3_QSYMBOLS_ADD)) && word) {
        if (word->type == PM_STRING_NODE)
            word->type = PM_SYMBOL_NODE;
        else if (word->type == PM_INTERPOLATED_STRING_NODE)
            word->type = PM_INTERPOLATED_SYMBOL_NODE;
    }
    return list_append(p, words, p3_from_node(word), location);
}

static pm_node_t *
new_error(struct parser_params *p, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_error_recovery_node_t *n = NEW_PM_NODE(error_recovery, ERROR_RECOVERY, *location);
    return &n->base;
}

static pm_node_t *
new_else(struct parser_params *p, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_else_node_t *n = NEW_PM_NODE(else, ELSE, loc);
    n->statements = p3_statements(q, p3_from_node(body));
    n->else_keyword_loc = *keyword;
    return (pm_node_t *)n;
}

static pm_node_t *
new_while(struct parser_params *p, enum p3_while_kind kind, pm_node_t *predicate_value, pm_node_t *body,
          const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *do_keyword, const YYLTYPE *end_keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    bool until = (kind == P3_UNTIL) || (kind == P3_UNTIL_MOD);
    pm_while_node_t *n = NEW_PM_NODE(while, WHILE, loc);
    if (until)
        n->base.type = PM_UNTIL_NODE;
    n->predicate = predicate_value;
    n->statements = p3_statements(q, p3_from_node(body));
    n->while_keyword_loc = *keyword;
    n->do_keyword_loc = optional_location(do_keyword);
    n->end_keyword_loc = optional_location(end_keyword);
    if ((kind == P3_WHILE_MOD) || (kind == P3_UNTIL_MOD)) {
        n->do_keyword_loc = (pm_location_t){0};
        n->end_keyword_loc = (pm_location_t){0};
        if (body && body->type == PM_BEGIN_NODE)
            n->base.flags |= PM_LOOP_FLAGS_BEGIN_MODIFIER;
    }
    return (pm_node_t *)n;
}

static pm_node_t *
new_return(struct parser_params *p, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_return_node_t *n = NEW_PM_NODE(return, RETURN, loc);
    n->arguments = p3_args(q, p3_from_sequence(arguments));
    n->keyword_loc = *keyword;
    return (pm_node_t *)n;
}

static pm_node_t *
new_break(struct parser_params *p, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_break_node_t *n = NEW_PM_NODE(break, BREAK, loc);
    n->arguments = p3_args(q, p3_from_sequence(arguments));
    n->keyword_loc = *keyword;
    return (pm_node_t *)n;
}

static pm_node_t *
new_next(struct parser_params *p, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_next_node_t *n = NEW_PM_NODE(next, NEXT, loc);
    n->arguments = p3_args(q, p3_from_sequence(arguments));
    n->keyword_loc = *keyword;
    return (pm_node_t *)n;
}

static pm_node_t *
new_redo(struct parser_params *p, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    return (pm_node_t *)(NEW_PM_NODE(redo, REDO, loc));
}

static pm_node_t *
new_retry(struct parser_params *p, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    return (pm_node_t *)(NEW_PM_NODE(retry, RETRY, loc));
}

static pm_node_t *
new_yield(struct parser_params *p, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *keyword)
{
    no_blockarg(p, arguments);

    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_yield_node_t *n = NEW_PM_NODE(yield, YIELD, loc);
    n->arguments = p3_args(q, p3_from_sequence(arguments));
    n->keyword_loc = *keyword;
    p3_delimiters(q, p3_from_sequence(arguments), &n->lparen_loc, &n->rparen_loc);
    return (pm_node_t *)n;
}

static pm_node_t *
new_super(struct parser_params *p, struct p3_sequence *arguments, const YYLTYPE *location, const YYLTYPE *keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_super_node_t *n = NEW_PM_NODE(super, SUPER, loc);
    n->arguments = p3_args(q, p3_from_sequence(arguments));
    n->block = p3_take_block(&n->arguments);
    n->keyword_loc = *keyword;
    p3_delimiters(q, p3_from_sequence(arguments), &n->lparen_loc, &n->rparen_loc);
    return (pm_node_t *)n;
}

static pm_node_t *
new_zsuper(struct parser_params *p, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_forwarding_super_node_t *n = NEW_PM_NODE(forwarding_super, FORWARDING_SUPER, loc);
    n->keyword_loc = loc;
    return (pm_node_t *)n;
}

static pm_node_t *
new_opt_arg(struct parser_params *p, ID name, pm_node_t *value,
            const YYLTYPE *operator, const YYLTYPE *location, const YYLTYPE *name_location)
{
    struct parse3_data *q = p->prism;
    pm_optional_parameter_node_t *node = NEW_PM_NODE(optional_parameter, OPTIONAL_PARAMETER, *location);
    node->name = p3_name(q, name);
    node->name_loc = *name_location;
    node->operator_loc = *operator;
    node->value = value;
    return &node->base;
}

static pm_node_t *
new_rest_arg(struct parser_params *p, ID name_value,
             const YYLTYPE *location, const YYLTYPE *operator, const YYLTYPE *name_location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_rest_parameter_node_t *n = NEW_PM_NODE(rest_parameter, REST_PARAMETER, loc);
    n->name = p3_name(q, name_value);
    n->name_loc = optional_location(name_location);
    n->operator_loc = *operator;
    return (pm_node_t *)n;
}

static pm_node_t *
new_kwrest_arg(struct parser_params *p, ID name_value,
               const YYLTYPE *location, const YYLTYPE *operator, const YYLTYPE *name_location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_keyword_rest_parameter_node_t *n = NEW_PM_NODE(keyword_rest_parameter, KEYWORD_REST_PARAMETER, loc);
    n->name = p3_name(q, name_value);
    n->name_loc = optional_location(name_location);
    n->operator_loc = *operator;
    return (pm_node_t *)n;
}

static pm_node_t *
new_block_arg(struct parser_params *p, ID name_value, const YYLTYPE *location, const YYLTYPE *operator,
              const YYLTYPE *name_location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    if (name_value == idNil) {
        pm_no_block_parameter_node_t *n = NEW_PM_NODE(no_block_parameter, NO_BLOCK_PARAMETER, loc);
        n->operator_loc = *operator;
        n->keyword_loc = optional_location(name_location);
        return (pm_node_t *)n;
    }
    {
        pm_block_parameter_node_t *n = NEW_PM_NODE(block_parameter, BLOCK_PARAMETER, loc);
        n->name = p3_name(q, name_value);
        n->name_loc = optional_location(name_location);
        n->operator_loc = *operator;
        return (pm_node_t *)n;
    }
}


static pm_node_t *
new_implicit_rest(struct parser_params *p, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    return (pm_node_t *)(NEW_PM_NODE(implicit_rest, IMPLICIT_REST, loc));
}

static pm_node_t *
new_block_parameters(struct parser_params *p, pm_parameters_node_t *parameters, struct p3_sequence *locals,
                     const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    if (!opening && p3_empty_parameters(parameters))
        return NULL;
    pm_location_t loc = *location;
    pm_block_parameters_node_t *n = NEW_PM_NODE(block_parameters, BLOCK_PARAMETERS, loc);
    n->parameters = parameters;
    if (p3_empty_parameters(n->parameters))
        n->parameters = NULL;
    n->opening_loc = optional_location(opening);
    n->closing_loc = optional_location(closing);
    n->locals = p3_list(q, p3_from_sequence(locals));
    return (pm_node_t *)n;
}

static pm_node_t *
args_with_numbered(struct parser_params *p, pm_node_t *args, int max_numparam, ID it_id, const YYLTYPE *loc)
{
    struct parse3_data *q = p->prism;
    if (max_numparam > NO_PARAM) {
        pm_numbered_parameters_node_t *node = NEW_PM_NODE(numbered_parameters, NUMBERED_PARAMETERS, *loc);
        node->maximum = max_numparam;
        return &node->base;
    }
    if (it_id) return (pm_node_t *)NEW_PM_NODE(it_parameters, IT_PARAMETERS, *loc);
    return args;
}

static void
numbered_parameter_locals(struct parser_params *p, pm_constant_id_list_t *locals, pm_node_t *parameters)
{
    if (parameters && parameters->type == PM_NUMBERED_PARAMETERS_NODE) {
        const pm_numbered_parameters_node_t *numbered = (const pm_numbered_parameters_node_t *)parameters;
        for (int i = 0; i < numbered->maximum; i++) {
            pm_constant_id_list_append(p->prism->arena, locals, p3_name(p->prism, p->lvtbl->args->tbl[i]));
        }
    }
}

static pm_block_node_t *
new_iter(struct parser_params *p, enum p3_brace_block_kind kind, pm_node_t *parameters_value, pm_node_t *body_value, const YYLTYPE *location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_block_node_t *n = NEW_PM_NODE(block, BLOCK, loc);
    numbered_parameter_locals(p, &n->locals, parameters_value);
    n->parameters = parameters_value;
    n->body = body_value;
    if (n->body && n->body->type == PM_STATEMENTS_NODE && !((pm_statements_node_t *)n->body)->body.size)
        n->body = NULL;
    return n;
}

static pm_node_t *
new_lambda(struct parser_params *p, pm_node_t *parameters_value, pm_lambda_node_t *n, const YYLTYPE *location,
           const YYLTYPE *operator)
{
    numbered_parameter_locals(p, &n->locals, parameters_value);
    n->parameters = parameters_value;
    n->base.location = *location;
    n->operator_loc = *operator;
    return (pm_node_t *)n;
}

static struct def_head *
new_def_head(struct parser_params *p, pm_node_t *receiver, ID name,
             struct lex_context ctxt, const YYLTYPE *keyword, const YYLTYPE *operator_location, const YYLTYPE *name_location)
{
    struct def_head *head = PM_ARENA_ALLOC(p->prism->arena, struct def_head);
    *head = (struct def_head){
        .receiver = receiver, .name = name, .ctxt = ctxt, .keyword_loc = *keyword,
        .numparam_save = numparam_push(p), .max_numparam = p->max_numparam,
        .operator_loc = operator_location ? *operator_location : NULL_LOC, .name_loc = *name_location
    };
    return head;
}

static pm_node_t *
new_defn(struct parser_params *p, struct def_head *head, pm_parameters_node_t *parameters, pm_node_t *body, bool endless,
         const YYLTYPE *location, const YYLTYPE *ending)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_def_node_t *node = NEW_PM_NODE(def, DEF, loc);
    node->receiver = head->receiver;
    node->name = p3_name(q, head->name);
    node->name_loc = head->name_loc;
    node->operator_loc = head->operator_loc;
    node->parameters = parameters;
    if (p3_empty_parameters(node->parameters)) node->parameters = NULL;
    node->body = body && body->type == PM_BEGIN_NODE ? body :
        (pm_node_t *)p3_statements_with_newline(q, p3_from_node(body), !endless);
    node->def_keyword_loc = head->keyword_loc;
    node->end_keyword_loc = endless ? (pm_location_t){0} : *ending;
    set_body_end(node->body, loc, node->end_keyword_loc);
    p3_delimiters(q, p3_from_node(&parameters->base), &node->lparen_loc, &node->rparen_loc);
    if (endless) {
        node->equal_loc = *ending;
    }
    return &node->base;
}

static pm_node_t *
new_class(struct parser_params *p, pm_node_t *name, pm_node_t *superclass, pm_node_t *body, const YYLTYPE *location,
          const YYLTYPE *keyword, const YYLTYPE *operator, const YYLTYPE *end_keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_class_node_t *n = NEW_PM_NODE(class, CLASS, loc);
    n->constant_path = name;
    n->name = n->constant_path->type == PM_CONSTANT_PATH_NODE
                  ? ((pm_constant_path_node_t *)n->constant_path)->name
                  : ((pm_constant_read_node_t *)n->constant_path)->name;
    n->superclass = superclass;
    n->body = body;
    if (n->body && n->body->type == PM_STATEMENTS_NODE)
        n->body = (pm_node_t *)p3_statements(q, p3_from_node(body));
    n->class_keyword_loc = *keyword;
    n->inheritance_operator_loc = *operator;
    n->end_keyword_loc = *end_keyword;
    set_body_end(n->body, loc, n->end_keyword_loc);
    return (pm_node_t *)n;
}

static pm_node_t *
new_module(struct parser_params *p, pm_node_t *name, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *keyword,
           const YYLTYPE *end_keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_module_node_t *n = NEW_PM_NODE(module, MODULE, loc);
    n->constant_path = name;
    n->name = n->constant_path->type == PM_CONSTANT_PATH_NODE
                  ? ((pm_constant_path_node_t *)n->constant_path)->name
                  : ((pm_constant_read_node_t *)n->constant_path)->name;
    n->body = body;
    if (n->body && n->body->type == PM_STATEMENTS_NODE)
        n->body = (pm_node_t *)p3_statements(q, p3_from_node(body));
    n->module_keyword_loc = *keyword;
    n->end_keyword_loc = *end_keyword;
    set_body_end(n->body, loc, n->end_keyword_loc);
    return (pm_node_t *)n;
}

static pm_node_t *
new_sclass(struct parser_params *p, pm_node_t *receiver, pm_node_t *body, const YYLTYPE *location,
           const YYLTYPE *keyword, const YYLTYPE *operator, const YYLTYPE *end_keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_singleton_class_node_t *n = NEW_PM_NODE(singleton_class, SINGLETON_CLASS, loc);
    n->expression = receiver;
    n->body = body;
    if (n->body && n->body->type == PM_STATEMENTS_NODE)
        n->body = (pm_node_t *)p3_statements(q, p3_from_node(body));
    n->class_keyword_loc = *keyword;
    n->operator_loc = *operator;
    n->end_keyword_loc = *end_keyword;
    set_body_end(n->body, loc, n->end_keyword_loc);
    return (pm_node_t *)n;
}

static pm_node_t *
new_preexe(struct parser_params *p, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *opening,
           const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_pre_execution_node_t *n = NEW_PM_NODE(pre_execution, PRE_EXECUTION, loc);
    n->statements = p3_statements(q, p3_from_node(body));
    n->opening_loc = *opening;
    n->closing_loc = *closing;
    return (pm_node_t *)n;
}

static pm_node_t *
new_postexe(struct parser_params *p, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *keyword,
            const YYLTYPE *opening, const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_post_execution_node_t *n = NEW_PM_NODE(post_execution, POST_EXECUTION, loc);
    n->statements = p3_statements(q, p3_from_node(body));
    n->keyword_loc = *keyword;
    n->opening_loc = *opening;
    n->closing_loc = *closing;
    return (pm_node_t *)n;
}

static pm_node_t *
new_alias(struct parser_params *p, pm_node_t *new_name, pm_node_t *old_name, const YYLTYPE *location,
          const YYLTYPE *keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_alias_method_node_t *n = NEW_PM_NODE(alias_method, ALIAS_METHOD, loc);
    n->new_name = new_name;
    n->old_name = old_name;
    n->keyword_loc = *keyword;
    return (pm_node_t *)n;
}

static pm_node_t *
new_valias(struct parser_params *p, ID new_name, pm_node_t *old_name, const YYLTYPE *location,
           const YYLTYPE *keyword, const YYLTYPE *name_location)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_alias_global_variable_node_t *n = NEW_PM_NODE(alias_global_variable, ALIAS_GLOBAL_VARIABLE, loc);
    n->new_name = gettable(p, new_name, name_location);
    n->old_name = old_name;
    n->keyword_loc = *keyword;
    return (pm_node_t *)n;
}

static pm_node_t *
new_undef(struct parser_params *p, struct p3_sequence *names, const YYLTYPE *location, const YYLTYPE *keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_undef_node_t *n = NEW_PM_NODE(undef, UNDEF, loc);
    n->names = p3_list(q, p3_from_sequence(names));
    n->keyword_loc = *keyword;
    return (pm_node_t *)n;
}

static pm_node_t *
new_ensure(struct parser_params *p, pm_node_t *body, const YYLTYPE *location, const YYLTYPE *keyword,
           uint32_t end_offset)
{
    struct parse3_data *q = p->prism;
    struct parse3_ensure *ensure = (struct parse3_ensure *)
        p3_alloc(q, PM_ENSURE_NODE, sizeof(*ensure), *location);
    ensure->body_location = ((struct parse3_statements *)body)->statement_location;
    ensure->end_offset = end_offset;
    pm_ensure_node_t *n = &ensure->node;
    n->statements = p3_statements(q, p3_from_node(body));
    n->ensure_keyword_loc = *keyword;
    return (pm_node_t *)n;
}

static pm_node_t *
new_resbody(struct parser_params *p, struct p3_sequence *exceptions, pm_node_t *reference, pm_node_t *body,
            pm_node_t *subsequent, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *operator,
            const YYLTYPE *then_keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    struct parse3_rescue *rescue = (struct parse3_rescue *)
        p3_alloc(q, PM_RESCUE_NODE, sizeof(*rescue), loc);
    rescue->end_offset = subsequent ? ((struct parse3_rescue *)subsequent)->end_offset :
        ((struct parse3_statements *)body)->end_offset;
    pm_rescue_node_t *n = &rescue->node;
    n->exceptions = p3_list(q, p3_from_sequence(exceptions));
    n->reference = reference;
    n->statements = p3_statements(q, p3_from_node(body));
    n->subsequent = (pm_rescue_node_t *)subsequent;
    n->keyword_loc = *keyword;
    n->operator_loc = *operator;
    n->then_keyword_loc = *then_keyword;
    n->base.location = p3_join(n->keyword_loc, n->statements  ? n->statements->base.location
                                               : n->reference ? n->reference->location
                                               : n->exceptions.size
                                                   ? n->exceptions.nodes[n->exceptions.size - 1]->location
                                                   : n->then_keyword_loc);
    if (n->subsequent)
        n->base.location = p3_join(n->base.location, n->subsequent->base.location);
    return (pm_node_t *)n;
}

static pm_node_t *
new_rescue_mod(struct parser_params *p, pm_node_t *body, pm_node_t *rescue_body, const YYLTYPE *location,
               const YYLTYPE *keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_rescue_modifier_node_t *n = NEW_PM_NODE(rescue_modifier, RESCUE_MODIFIER, loc);
    n->expression = body;
    n->rescue_expression = rescue_body;
    n->base.location = p3_join(n->expression->location, n->rescue_expression->location);
    n->keyword_loc = *keyword;
    return (pm_node_t *)n;
}

static pm_node_t *
new_begin(struct parser_params *p, pm_node_t *body_value, const YYLTYPE *location, const YYLTYPE *keyword,
          const YYLTYPE *opening, const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    if (opening != NULL) {
        pm_pinned_expression_node_t *n = NEW_PM_NODE(pinned_expression, PINNED_EXPRESSION, loc);
        n->expression = body_value;
        n->operator_loc = *keyword;
        n->lparen_loc = optional_location(opening);
        n->rparen_loc = *closing;
        return (pm_node_t *)n;
    }
    {
        pm_node_t *body = body_value;
        pm_begin_node_t *n;
        if (body && body->type == PM_BEGIN_NODE)
            n = (pm_begin_node_t *)body;
        else {
            struct parse3_begin *begin = (struct parse3_begin *)p3_alloc(q, PM_BEGIN_NODE, sizeof(*begin), loc);
            begin->statement_location = ((struct parse3_statements *)body_value)->statement_location;
            n = &begin->node;
            n->statements = p3_statements(q, p3_from_node(body_value));
        }
        n->base.location = loc;
        n->begin_keyword_loc = *keyword;
        set_begin_end(n, *closing);
        return (pm_node_t *)n;
    }
}

static struct p3_sequence *
new_case_branch(struct parser_params *p, enum p3_when_kind kind, p3_value_t conditions, pm_node_t *body,
                p3_value_t subsequent, const YYLTYPE *location, const YYLTYPE *keyword, const YYLTYPE *then_keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_node_t *condition;
    if (kind == P3_WHEN) {
        pm_when_node_t *n = NEW_PM_NODE(when, WHEN, loc);
        n->conditions = p3_list(q, conditions);
        for (uint32_t i = 0; i < n->conditions.size; i++)
            if (n->conditions.nodes[i]->type == PM_STRING_NODE)
                n->conditions.nodes[i]->flags = (n->conditions.nodes[i]->flags |
                                                 PM_NODE_FLAG_STATIC_LITERAL | PM_STRING_FLAGS_FROZEN) &
                                                ~PM_STRING_FLAGS_MUTABLE;
        n->statements = p3_statements(q, p3_from_node(body));
        n->when_keyword_loc = *keyword;
        n->then_keyword_loc = *then_keyword;
        n->base.location = p3_join(p3_join(n->when_keyword_loc, n->then_keyword_loc),
                                   n->statements ? n->statements->base.location : p3_vloc(conditions));
        condition = &n->base;
    }
    else {
        pm_in_node_t *n = NEW_PM_NODE(in, IN, loc);
        n->pattern = p3_as_node(p, conditions);
        n->statements = p3_statements(q, p3_from_node(body));
        n->in_keyword_loc = *keyword;
        n->then_keyword_loc = *then_keyword;
        n->base.location = p3_join(p3_join(n->in_keyword_loc, n->then_keyword_loc),
                                   n->statements ? n->statements->base.location : n->pattern->location);
        condition = &n->base;
    }
    return p3_to_sequence(p3_values(p, 2, P3_WRAP(condition), subsequent));
}

static pm_node_t *
new_match(struct parser_params *p, pm_node_t *value, pm_node_t *pattern, bool required, const YYLTYPE *location,
          const YYLTYPE *operator)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = p3_join(value->location, pattern->location);
    if (required) {
        pm_match_required_node_t *n = NEW_PM_NODE(match_required, MATCH_REQUIRED, loc);
        n->value = value;
        n->pattern = pattern;
        n->operator_loc = *operator;
        return &n->base;
    }
    pm_match_predicate_node_t *n = NEW_PM_NODE(match_predicate, MATCH_PREDICATE, loc);
    n->value = value;
    n->pattern = pattern;
    n->keyword_loc = *operator;
    return &n->base;
}

static pm_node_t *
new_case(struct parser_params *p, pm_node_t *predicate, struct p3_sequence *conditions_value, const YYLTYPE *location,
         const YYLTYPE *keyword, const YYLTYPE *end_keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_node_list_t conditions = {0};
    p3_value_t branch = p3_from_sequence(conditions_value);
    /* case_body and p_case_body build [branch, subsequent] pairs. */
    while (p3_sequence_p(branch)) {
        pm_node_list_append(q->arena, &conditions, p3_node(p3_sequence_at(branch, 0)));
        branch = p3_sequence_at(branch, 1);
    }
    pm_node_t *tail = p3_node(branch);
    if (tail)
        pm_node_list_append(q->arena, &conditions, tail);
    bool pattern = false;
    pm_else_node_t *otherwise = NULL;
    pm_node_list_t kept = {0};
    for (uint32_t i = 0; i < conditions.size; i++) {
        pm_node_t *child = conditions.nodes[i];
        if (child->type == PM_ELSE_NODE)
            otherwise = (pm_else_node_t *)child;
        else {
            if (child->type == PM_IN_NODE)
                pattern = true;
            pm_node_list_append(q->arena, &kept, child);
        }
    }
    pm_case_node_t *n = NEW_PM_NODE(case, CASE, loc);
    n->predicate = predicate;
    n->conditions = kept;
    n->else_clause = otherwise;
    n->case_keyword_loc = *keyword;
    n->end_keyword_loc = *end_keyword;
    p3_conditional_end((pm_node_t *)otherwise, n->end_keyword_loc);
    if (pattern)
        n->base.type = PM_CASE_MATCH_NODE;
    return (pm_node_t *)n;
}

static pm_node_t *
new_for(struct parser_params *p, p3_value_t index, pm_node_t *collection, pm_node_t *body, const YYLTYPE *location,
        const YYLTYPE *for_keyword, const YYLTYPE *index_location, const YYLTYPE *in_keyword, const YYLTYPE *do_keyword, const YYLTYPE *end_keyword)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_for_node_t *n = NEW_PM_NODE(for, FOR, loc);
    n->index = p3_sequence_p(index) ? p3_multi_target(q, index, *index_location) : p3_as_node(p, index);
    n->collection = collection;
    n->statements = p3_statements(q, p3_from_node(body));
    n->for_keyword_loc = *for_keyword;
    n->in_keyword_loc = *in_keyword;
    n->do_keyword_loc = *do_keyword;
    n->end_keyword_loc = *end_keyword;
    return (pm_node_t *)n;
}

static pm_node_t *
new_aryptn(struct parser_params *p, pm_node_t *constant, struct p3_sequence *pre, pm_node_t *rest_value,
           struct p3_sequence *post, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_array_pattern_node_t *n = NEW_PM_NODE(array_pattern, ARRAY_PATTERN, loc);
    n->constant = constant;
    n->requireds = p3_list(q, p3_from_sequence(pre));
    n->rest = rest_value;
    n->posts = p3_list(q, p3_from_sequence(post));
    n->opening_loc = optional_location(opening);
    n->closing_loc = optional_location(closing);
    if (!n->rest && !n->posts.size && pre && pre->trailing_comma.length)
        n->rest = (pm_node_t *)NEW_PM_NODE(implicit_rest, IMPLICIT_REST, pre->trailing_comma);
    return (pm_node_t *)n;
}

static pm_node_t *
new_fndptn(struct parser_params *p, pm_node_t *constant, pm_node_t *left_value, struct p3_sequence *requireds,
           pm_node_t *right_value, const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_find_pattern_node_t *n = NEW_PM_NODE(find_pattern, FIND_PATTERN, loc);
    n->constant = constant;
    n->requireds = p3_list(q, p3_from_sequence(requireds));
    n->left = (pm_splat_node_t *)left_value;
    n->right = (pm_splat_node_t *)right_value;
    n->opening_loc = optional_location(opening);
    n->closing_loc = optional_location(closing);
    return (pm_node_t *)n;
}

static pm_node_t *
new_implicit_pattern_target(struct parser_params *p, ID id, const pm_symbol_node_t *key)
{
    struct parse3_data *q = p->prism;
    pm_implicit_node_t *implicit = NEW_PM_NODE(implicit, IMPLICIT, key->content_loc);
    implicit->value = assignable(p, id, &key->content_loc);
    return &implicit->base;
}

static pm_node_t *
new_hshptn(struct parser_params *p, pm_node_t *constant, struct p3_sequence *elements, pm_node_t *rest_value,
           const YYLTYPE *location, const YYLTYPE *opening, const YYLTYPE *closing)
{
    struct parse3_data *q = p->prism;
    pm_location_t loc = *location;
    pm_hash_pattern_node_t *n = NEW_PM_NODE(hash_pattern, HASH_PATTERN, loc);
    n->constant = constant;
    n->rest = rest_value;
    if (elements)
        for (long i = 0; i < p3_sequence_size(p3_from_sequence(elements)); i++) {
            p3_value_t pair = p3_sequence_at(p3_from_sequence(elements), i);
            if (!p3_sequence_p(pair) || p3_sequence_size(pair) < 2)
                continue;
            p3_value_t token = p3_sequence_at(pair, 0), value = p3_sequence_at(pair, 1);
            pm_node_t *key = p3_to_node(token);
            pm_assoc_node_t *assoc = NEW_PM_NODE(assoc, ASSOC, p3_join(key->location, p3_vloc(value)));
            assoc->key = key;
            assoc->value = p3_as_node(p, value);
            pm_node_list_append(q->arena, &n->elements, &assoc->base);
        }
    n->opening_loc = optional_location(opening);
    n->closing_loc = optional_location(closing);
    pm_location_t extent = n->constant ? n->constant->location : (pm_location_t){0};
    extent = p3_join(extent, n->opening_loc);
    extent = p3_join(extent, n->closing_loc);
    for (uint32_t i = 0; i < n->elements.size; i++)
        extent = p3_join(extent, n->elements.nodes[i]->location);
    if (n->rest)
        extent = p3_join(extent, n->rest->location);
    if (extent.length)
        n->base.location = extent;
    return (pm_node_t *)n;
}


static VALUE
parse3_syntax_error(struct parse3_data *q)
{
    VALUE error = rb_exc_new_str(rb_eSyntaxError, q->errors);
    rb_ivar_set(error, rb_intern_const("@path"), q->path);
    return error;
}

static void
parse3_compile_error(struct parser_params *p, const char *format, ...)
{
    va_list args;
    va_start(args, format);
    VALUE message = rb_vsprintf(format, args);
    va_end(args);
#ifdef RIPPER
    ripper_dispatch1(p, rb_intern("compile_error"), message);
    p->error_p = true;
#else
    parse3_compile_error_at(p, p->ruby_sourceline, NULL, message);
#endif
}

#ifndef RIPPER
static void
parse3_compile_error_at(struct parser_params *p, int lineno, const rb_code_location_t *loc, VALUE message)
{
    VALUE error = rb_sprintf("%s:%d: %s\n", p->ruby_sourcefile, lineno, StringValueCStr(message));
    rb_enc_associate(error, p->enc);
    if (p->lex.lastline && (!loc || loc->beg_pos.lineno == p->ruby_sourceline)) {
        rb_code_location_t current;
        if (!loc) {
            current = current_code_location(p);
            loc = &current;
        }
        VALUE exception = rb_exc_new_str(rb_eSyntaxError, error);
        ruby_show_error_line(p, exception, loc, p->ruby_sourceline, p->lex.lastline);
    }
    if (NIL_P(p->prism->errors)) p->prism->errors = error;
    else rb_str_append(p->prism->errors, error);
    p->error_p = true;
}
#endif

static void
parse3_error_at(struct parser_params *p, pm_location_t location, const char *message)
{
#ifdef RIPPER
    parse3_compile_error(p, "%s", message);
#else
    int line = pm_line_offset_list_line_column(&p->prism->parser->line_offsets, location.start, p->prism->options->line).line;
    VALUE error = rb_sprintf("%s:%d: %s\n", p->ruby_sourcefile, line, message);
    rb_enc_associate(error, p->enc);
    const char *source = RSTRING_PTR(p->prism->source);
    long size = RSTRING_LEN(p->prism->source);
    uint32_t start = location.start, end = location.start;
    while (start && source[start - 1] != '\n') start--;
    while (end < size && source[end] != '\n') end++;
    rb_str_catf(error, "> %d | %.*s\n    | ", line, (int)(end - start), source + start);
    for (uint32_t i = start; i < location.start; i++) rb_str_cat_cstr(error, " ");
    rb_str_cat_cstr(error, "^");
    for (uint32_t i = 1; i < location.length; i++) rb_str_cat_cstr(error, "~");
    rb_str_catf(error, " %s\n", message);
    if (NIL_P(p->prism->errors)) p->prism->errors = error;
    else rb_str_append(p->prism->errors, error);
    p->error_p = true;
#endif
}

#ifndef RIPPER
static rb_parser_string_t *
p3_gets(struct parser_params *p, rb_parser_input_data input, int line)
{
    struct lex_pointer_string *data = (struct lex_pointer_string *)input;
    if (data->ptr >= RSTRING_LEN(data->str))
        return NULL;
    p->lex.next_line_offset = (uint32_t)data->ptr;
    const char *start = RSTRING_PTR(data->str) + data->ptr;
    long length = RSTRING_LEN(data->str) - data->ptr;
    const char *end = memchr(start, '\n', length);
    if (end)
        length = end + 1 - start;
    data->ptr += length;
    return rb_parser_encoding_string_new(p, start, length, rb_enc_get(data->str));
}

static void
p3_mark(void *ptr)
{
    struct parse3_data *q = ptr;
    if (!q) return;
    rb_gc_mark(q->source);
    rb_gc_mark(q->path);
    rb_gc_mark(q->errors);
    if (q->ruby_parser)
        rb_ruby_parser_mark(q->ruby_parser);
}
static void
p3_free(void *ptr)
{
    struct parse3_data *q = ptr;
    if (!q) return;
    if (q->ruby_parser)
        rb_ruby_parser_free(q->ruby_parser);
    ruby_xfree(q);
}
static const rb_data_type_t p3_type = {
    "parse3 parser", {p3_mark, p3_free, NULL}, 0, 0, RUBY_TYPED_FREE_IMMEDIATELY};

static VALUE
parse3_parse_body(VALUE owner)
{
    struct parse3_data *q;
    TypedData_Get_Struct(owner, struct parse3_data, &p3_type, q);
    q->parser->stack_base = (uintptr_t)&q;
    const pm_options_t *options = q->options;
    pm_line_offset_list_clear(&q->parser->line_offsets);
    for (long i = 0; i < RSTRING_LEN(q->source); i++) {
        if (RSTRING_PTR(q->source)[i] == '\n')
            pm_line_offset_list_append(&q->parser->metadata_arena, &q->parser->line_offsets, (uint32_t)i + 1);
    }
    struct parser_params *p = q->ruby_parser = ruby_xcalloc(1, sizeof(struct parser_params));
    parser_initialize(p);
    p->prism = q;
    p->debug = q->debug;
    q->input.str = q->source;
    p->lex.gets = p3_gets;
    p->lex.input = &q->input;
    p->ruby_sourcefile_string = q->path;
    p->ruby_sourcefile = StringValueCStr(q->path);
    p->ruby_sourceline = options->line - 1;
    /* pm_parser_new has already located a Ruby shebang (including -x). */
    q->input.ptr = q->parser->current.start - q->parser->start;
    for (long i = 0; i < q->input.ptr; i++) {
        if (RSTRING_PTR(q->source)[i] == '\n') p->ruby_sourceline++;
    }
    p->enc = rb_enc_find(pm_parser_encoding_name(q->parser));
    rb_enc_associate(q->source, p->enc);
    p->frozen_string_literal = options->frozen_string_literal == PM_OPTIONS_FROZEN_STRING_LITERAL_UNSET ? -1 :
                              options->frozen_string_literal == PM_OPTIONS_FROZEN_STRING_LITERAL_ENABLED;
    parser_prepare(p);
    yyparse(p);
    if (p->error_p)
        rb_exc_raise(parse3_syntax_error(q));
    const char *encoding_name = rb_enc_name(p->enc);
    q->parser->encoding = pm_encoding_find((const uint8_t *)encoding_name,
                                           (const uint8_t *)encoding_name + strlen(encoding_name));
    q->parser->frozen_string_literal = p->frozen_string_literal < 0 ? PM_OPTIONS_FROZEN_STRING_LITERAL_UNSET :
                                      p->frozen_string_literal ? PM_OPTIONS_FROZEN_STRING_LITERAL_ENABLED :
                                      PM_OPTIONS_FROZEN_STRING_LITERAL_DISABLED;
    pm_node_t *root = q->result;
    pm_visit_node(root, p3_finalize, q);
    pm_visit_node(root, parse3_literal_flags, q);
    struct p3_scope *outer = NULL;
    for (size_t i = 0; i + 1 < options->scopes_count; i++) {
        struct p3_scope *scope = pm_arena_zalloc(q->arena, sizeof(*scope), PRISM_ALIGNOF(struct p3_scope));
        scope->data = q;
        scope->outer = outer;
        scope->locals = pm_arena_zalloc(q->arena, sizeof(*scope->locals), PRISM_ALIGNOF(pm_constant_id_list_t));
        const pm_options_scope_t *input = &options->scopes[i];
        for (size_t j = 0; j < input->locals_count; j++) {
            const pm_string_t *name = &input->locals[j];
            if (pm_string_length(name)) {
                pm_constant_id_t id = pm_parser_constant_insert(q->parser, pm_string_source(name), pm_string_length(name));
                pm_constant_id_list_append(q->arena, scope->locals, id);
            }
        }
        outer = scope;
    }
    struct p3_scope top = {q, outer, &((pm_program_node_t *)root)->locals};
    pm_visit_child_nodes(root, p3_collect, &top);
    pm_visit_child_nodes(root, p3_resolve, &top);
    if (q->parser->command_line & (PM_OPTIONS_COMMAND_LINE_N | PM_OPTIONS_COMMAND_LINE_P)) {
        pm_program_node_t *program = (pm_program_node_t *)root;
        program->statements = pm_parser_wrap_statements(q->parser, program->statements);
    }
    if (p->error_p || !NIL_P(q->errors)) rb_exc_raise(parse3_syntax_error(q));
    return Qnil;
}

VALUE
rb_parse3_parse(pm_parse_result_t *result, pm_node_t **node)
{
    size_t length = pm_source_length(result->source);
    if (length > UINT32_MAX) return rb_exc_new_cstr(rb_eArgError, "parse3.y: source is too large");
    struct parse3_data *q;
    VALUE owner = TypedData_Make_Struct(rb_cObject, struct parse3_data, &p3_type, q);
    q->source = rb_str_new((const char *)pm_source_source(result->source), length);
    const pm_string_t *path = pm_parser_filepath(result->parser);
    q->path = rb_str_new((const char *)pm_string_source(path), pm_string_length(path));
    q->string_segment_start = UINT32_MAX;
    q->errors = Qnil;
    q->arena = result->arena;
    q->parser = result->parser;
    q->options = result->options;
    q->debug = result->parse3_debug;
    int state;
    VALUE previous_error = rb_errinfo(), error = Qnil;
    rb_protect(parse3_parse_body, owner, &state);
    if (state == TAG_RAISE) {
        error = rb_errinfo();
        rb_set_errinfo(previous_error);
    }
    else {
        *node = q->result;
        error = Qnil;
    }
    if (q->ruby_parser) {
        rb_ruby_parser_free(q->ruby_parser);
        q->ruby_parser = NULL;
    }
    /* Parsing is finished: do not retain its source and native bookkeeping
     * until the next Ruby GC, especially for frequently evaluated strings. */
    RTYPEDDATA_DATA(owner) = NULL;
    ruby_xfree(q);
    RB_GC_GUARD(owner);
    if (state && state != TAG_RAISE) rb_jump_tag(state);
    return error;
}

VALUE
rb_parse3_parse_stream(pm_parse_result_t *result, pm_node_t **node)
{
    bool eof;
    VALUE error;
    do {
        eof = pm_source_stream_read(result->source, result->options);
        if (result->parser) {
            pm_parser_free(result->parser);
            pm_arena_cleanup(result->arena);
        }
        result->parser = pm_parser_new(result->arena, pm_source_source(result->source),
                                      pm_source_length(result->source), result->options);
        error = rb_parse3_parse(result, node);
    } while (!eof && result->parser->data_loc.length == 0);
    return error;
}

#endif /* !RIPPER */
