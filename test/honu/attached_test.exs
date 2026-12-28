defmodule Honu.AttachedTest do
  use ExUnit.Case, async: true

  alias Honu.Attachments.Blob
  alias HonuTest.User
  alias HonuTest.UserAttachment

  test "only an attached blob or an attachment with that loaded blob qualifies" do
    for status <- [nil, :uploading, :staged, :attached, :deleted, :purging] do
      blob = %Blob{status: status}
      assert Honu.attached?(blob) == (status == :attached)
      assert Honu.attached?(%UserAttachment{blob: blob}) == (status == :attached)
    end
  end

  test "nil, empty and unloaded associations have no attached files" do
    refute Honu.attached?(nil)
    refute Honu.attached?([])
    refute Honu.attached?(%User{}.avatar)
    refute Honu.attached?(%User{}.documents)
    refute Honu.attached?(%UserAttachment{})
    refute Honu.attached?(%UserAttachment{blob: nil})
  end

  test "a collection qualifies if any element is attached" do
    other = [nil, %UserAttachment{}, %Blob{status: :staged}]
    refute Honu.attached?(other)
    assert Honu.attached?(other ++ [%UserAttachment{blob: %Blob{status: :attached}}])
    assert Honu.attached?([%Blob{status: :attached} | other])
  end
end
