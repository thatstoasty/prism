"""`OptType`, the value type shared by flags and positional arguments."""
comptime _ARRAY_PREFIX = "std.collections.array.Array["
"""How the reflected name of an `Array` begins."""


def _array_parts(name: StaticString) -> Tuple[StaticString, StaticString]:
    """Splits the reflected name of an `Array` into its element type and its length.

    Args:
        name: A reflected name, such as `std.collections.array.Array[SIMD[DType.int, 1], 2 : SIMD[DType.int, 1]]`.

    Returns:
        The element type's reflected name and the length, such as `SIMD[DType.int, 1]` and `2`.
    """
    var inner = name[byte = _ARRAY_PREFIX.byte_length() : name.byte_length() - 1]

    # The element type may contain commas of its own, so split at the first top-level one.
    var depth = 0
    var comma = -1
    for i in range(inner.byte_length()):
        var byte = inner[byte = i : i + 1]
        if byte == "[":
            depth += 1
        elif byte == "]":
            depth -= 1
        elif byte == "," and depth == 0:
            comma = i
            break

    var element = inner[byte=0:comma]
    var rest = inner[byte = comma + 1 :].lstrip(" ")
    var end = rest.find(" ")
    var length = rest[byte = 0 : end.or_else(rest.byte_length())]
    return (element, length)


@fieldwise_init
struct OptType(Equatable, ImplicitlyCopyable, Writable):
    """The type of value a flag or positional argument holds."""

    var value: UInt8
    """The value of the type."""
    var name: StaticString
    """The reflected name of the Mojo type this was derived from.

    Two different user-defined types both land on `Custom`, so the discriminant alone cannot tell
    them apart. Carrying the name here does, and since equality is field-wise, a lookup for one
    custom type no longer matches a flag declared as another. `reflect` reports a qualified name,
    so identically named types in different modules stay distinct too.
    """
    comptime String = Self(0, "String")
    """A string value."""
    comptime Bool = Self(1, "Bool")
    """A boolean value."""
    comptime Int = Self(2, "Int")
    """A signed integer value."""
    comptime Int8 = Self(3, "Int8")
    """An 8-bit signed integer value."""
    comptime Int16 = Self(4, "Int16")
    """A 16-bit signed integer value."""
    comptime Int32 = Self(5, "Int32")
    """A 32-bit signed integer value."""
    comptime Int64 = Self(6, "Int64")
    """A 64-bit signed integer value."""
    comptime UInt = Self(7, "UInt")
    """An unsigned integer value."""
    comptime UInt8 = Self(8, "UInt8")
    """An 8-bit unsigned integer value."""
    comptime UInt16 = Self(9, "UInt16")
    """A 16-bit unsigned integer value."""
    comptime UInt32 = Self(10, "UInt32")
    """A 32-bit unsigned integer value."""
    comptime UInt64 = Self(11, "UInt64")
    """A 64-bit unsigned integer value."""
    comptime Float16 = Self(12, "Float16")
    """A 16-bit floating point value."""
    comptime Float32 = Self(13, "Float32")
    """A 32-bit floating point value."""
    comptime Float64 = Self(14, "Float64")
    """A 64-bit floating point value."""
    comptime List = Self(15, "List")
    """A list of values that can be converted to/from strings."""
    comptime Custom = Self(16, "Custom")
    """Custom types."""
    comptime Array = Self(17, "Array")
    """A fixed-size array of values that can be converted to/from strings."""

    def __init__(out self, type: StaticString):
        """Constructs the `OptType` matching a Mojo type's name.

        Args:
            type: A type name as reported by `reflect[T].name()`.

        #### Notes:
        - `Flag.new` and `Arg.new` use this to derive a flag or argument's type from their `T`,
          which is what tells the parser whether it takes a following value.
        - The scalar names are the reflected spellings, so `Int` arrives as `SIMD[DType.int, 1]`
          rather than `Int`. Anything unrecognized becomes `Custom`, which is how a user's own type
          is accommodated; note that every such type shares that one value.
        """
        if type == "String":
            return Self.String
        elif type == "Bool":
            return Self.Bool
        elif type == "SIMD[DType.int, 1]":
            return Self.Int
        elif type == "SIMD[DType.int8, 1]":
            return Self.Int8
        elif type == "SIMD[DType.int16, 1]":
            return Self.Int16
        elif type == "SIMD[DType.int32, 1]":
            return Self.Int32
        elif type == "SIMD[DType.int64, 1]":
            return Self.Int64
        elif type == "SIMD[DType.uint, 1]":
            return Self.UInt
        elif type == "SIMD[DType.uint8, 1]":
            return Self.UInt8
        elif type == "SIMD[DType.uint16, 1]":
            return Self.UInt16
        elif type == "SIMD[DType.uint32, 1]":
            return Self.UInt32
        elif type == "SIMD[DType.uint64, 1]":
            return Self.UInt64
        elif type == "SIMD[DType.float16, 1]":
            return Self.Float16
        elif type == "SIMD[DType.float32, 1]":
            return Self.Float32
        elif type == "SIMD[DType.float64, 1]":
            return Self.Float64
        elif type.startswith(_ARRAY_PREFIX):
            # Keep the name: it carries the element type and the length, so arrays of different
            # elements or lengths stay distinct.
            return Self(Self.Array.value, type)
        elif type.startswith("List"):
            # Keep the name: `List[String]` and `List[Int]` are different types, and without it a
            # lookup for one matches a flag declared as the other.
            return Self(Self.List.value, type)
        else:
            # Keep the name: it is the only thing distinguishing one custom type from another.
            return Self(Self.Custom.value, type)

    def is_custom_type(self) -> Bool:
        """Returns if the type came from a user-defined type.

        Returns:
            True if the type is a custom type, False otherwise.

        #### Notes:
        - Comparing against `OptType.Custom` directly does not work, because every custom type
          carries its own name to keep it distinct from other custom types, and equality is
          field-wise. This compares only the discriminant.
        """
        return self.value == Self.Custom.value

    def is_list_type(self) -> Bool:
        """Returns if the type is a list of values.

        Returns:
            True if the type is a list type, False otherwise.

        #### Notes:
        - Comparing against `OptType.List` directly does not work, because a list carries its
          element type in its name to stay distinct from lists of other elements, and equality is
          field-wise. This compares only the discriminant.
        """
        return self.value == Self.List.value

    def is_array_type(self) -> Bool:
        """Returns if the type is a fixed-size array of values.

        Returns:
            True if the type is an array type, False otherwise.
        """
        return self.value == Self.Array.value

    def takes_multiple_values(self) -> Bool:
        """Returns if a flag of this type collects a value from each time it is passed.

        Returns:
            True for lists and arrays, False otherwise.

        #### Notes:
        - Such a flag accumulates when repeated, `--size 800 --size 600`, where any other flag keeps
          only its last value.
        """
        return self.is_list_type() or self.is_array_type()

    def element(self) -> Self:
        """Returns the element type of a list or array type.

        Returns:
            The element type, or this type itself when it is neither.
        """
        if self.is_list_type():
            return Self(self.name[byte = 5 : self.name.byte_length() - 1])
        if self.is_array_type():
            return Self(_array_parts(self.name)[0])
        return self

    def array_length(self) -> Int:
        """Returns the number of elements an array type holds.

        Returns:
            The array's length, or 0 when this is not an array type.
        """
        if not self.is_array_type():
            return 0
        try:
            return atol(_array_parts(self.name)[1])
        except:
            return 0

    def display_name(self) -> String:
        """Returns the type's name as it would be written in Mojo, for messages.

        Returns:
            The name, such as `Int`, `List[Int]` or `Array[Int, 2]`.

        #### Notes:
        - `name` holds the reflected spelling, which for a list reports its elements' internal
          form: `List[SIMD[DType.int, 1]]`. This renders the element type the way it is written.
        """
        if self.is_list_type():
            return String("List[", self.element().display_name(), "]")
        if self.is_array_type():
            return String("Array[", self.element().display_name(), ", ", self.array_length(), "]")
        return String(self.name)

    def is_int_type(self) -> Bool:
        """Returns if the type is an integer type.

        Returns:
            True if the type is an integer type, False otherwise.
        """
        return self in [
            Self.Int,
            Self.Int8,
            Self.Int16,
            Self.Int32,
            Self.Int64,
            Self.UInt,
            Self.UInt8,
            Self.UInt16,
            Self.UInt32,
            Self.UInt64,
        ]

    def is_float_type(self) -> Bool:
        """Returns if the type is an float type.

        Returns:
            True if the type is an float type, False otherwise.
        """
        return self in [Self.Float16, Self.Float32, Self.Float64]
