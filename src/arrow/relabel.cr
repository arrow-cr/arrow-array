require "./array_equality"

module Arrow
  abstract class ColumnArray
    # Returns a new handle on this array that declares `data_type`, which may differ from the
    # current type only in the names, nullability, and metadata of nested fields
    # (`DataType#same_layout?`). Children are relabelled to match. Raises `TypeError` for any
    # other type; does not check that children declared non-nullable have no nulls (see
    # `#validate!`).
    #
    # ```
    # lists = Arrow::ListArray.from_int64_lists([[1_i64]])
    # element = Arrow::Field.new("element", Arrow::DataType.int64, nullable: false)
    # strict = lists.with_data_type(Arrow::DataType.list(element))
    # strict.data_type.to_s # => "List<element: Int64 not null>"
    # ```
    def with_data_type(data_type : DataType) : ColumnArray
      unless self.data_type.same_layout?(data_type)
        raise TypeError.new("Cannot relabel #{self.data_type} array as #{data_type}")
      end
      types = data_type.child_types
      return retain unless types

      Handles.collect do |handles|
        relabel = ->(child : ColumnArray, index : Int32) { handles.add(child.with_data_type(types[index])).as(ColumnArray) }
        bitmap = is_a?(ComputedValidity) || is_a?(ConstantArray) ? nil : handles.add(validity.try(&.retain))
        case array = self
        when ListArray
          ListArray.new(handles.add(array.offsets.retain), relabel.call(array.values, 0), length, bitmap, array.offset, data_type)
        when ListViewArray
          ListViewArray.new(
            handles.add(array.offsets.retain), handles.add(array.sizes.retain), relabel.call(array.values, 0),
            length, bitmap, data_type
          )
        when FixedSizeListArray
          FixedSizeListArray.new(relabel.call(array.values, 0), array.list_size, length, bitmap, data_type)
        when StructArray
          children = array.children.map_with_index { |child, i| relabel.call(child, i) }
          StructArray.new(data_type.child_names || array.field_names, children, length, bitmap, data_type)
        when MapArray
          children = array.entries.children.map_with_index { |child, i| relabel.call(child, i) }
          entries_validity = handles.add(array.entries.validity.try(&.retain))
          entries = StructArray.new(
            [data_type.map_key_name, data_type.map_value_name], children, array.entries.length, entries_validity,
            DataType.struct_type(data_type.child_fields || [] of Field)
          )
          MapArray.new(handles.add(array.offsets.retain), entries, length, bitmap, array.offset, data_type)
        when DictionaryArray
          DictionaryArray.new(handles.add(array.keys.retain), relabel.call(array.values, 1), bitmap, data_type)
        when UnionArray
          children = array.children.map_with_index { |child, i| relabel.call(child, i) }
          UnionArray.new(
            handles.add(array.type_ids.retain), children, length, data_type, handles.add(array.offsets.try(&.retain))
          )
        when RunEndEncodedArray
          RunEndEncodedArray.new(
            handles.add(array.run_ends.retain), relabel.call(array.values, 1), length, array.offset, data_type
          )
        when ConstantArray
          ConstantArray.new(handles.add(array.value.with_data_type(data_type)), length)
        else
          raise UnsupportedError.new("Cannot relabel #{array.class}")
        end
      end
    end
  end
end
