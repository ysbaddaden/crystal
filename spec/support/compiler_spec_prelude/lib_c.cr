{% if flag?(:msvc) %}
  @[Link("legacy_stdio_definitions")]
{% end %}
lib LibC
  {% if flag?(:bits64) %}
    alias SizeT = UInt64
  {% else %}
    alias SizeT = UInt32
  {% end %}

  {% if flag?(:win32) %}
    alias Char = UInt8
    alias UChar = Char
    alias SChar = Int8
    alias Short = Int16
    alias UShort = UInt16
    alias Int = Int32
    alias UInt = UInt32
    alias ULongLong = UInt64
  {% end %}

  {% if flag?(:bits32) || flag?(:win32) %}
    alias Long = Int32
    alias ULong = UInt32
  {% elsif flag?(:bits64) %}
    alias Long = Int64
    alias ULong = UInt64
  {% else %}
    {% raise "Architecture with unsupported word size" %}
  {% end %}

  fun abort : NoReturn
  fun exit(Int32) : NoReturn
  fun puts(UInt8*) : Int32
  fun printf(UInt8*, ...) : Int32
  fun snprintf(UInt8*, SizeT, UInt8*, ...) : Int32
  fun strcmp(UInt8*, UInt8*) : Int32
end
