defmodule Honu.BlobClaimTest do
  use HonuTest.MigrationCase, async: false

  import Ecto.Changeset
  import Honu.Changeset

  alias Ecto.Adapters.SQL.Sandbox
  alias Ecto.Multi
  alias Honu.Attachments.Blob
  alias Honu.Migrations.Generator
  alias Honu.Storage.Disk
  alias HonuTest.Book
  alias HonuTest.BookAttachment
  alias HonuTest.User
  alias HonuTest.UserAttachment

  @moduletag :commit
  @image "test/support/images/elixir.png"

  setup context do
    legacy(context)
    tables = Generator.tables([Book, User])
    assert :ok = migrate(context, 3, Generator.upgrade(tables))
    upgrade_from_v3(context)
    :ok
  end

  @tag commit: false
  test "an insert uses the repository's current schema when there is no prefix", %{prefix: prefix} do
    assert Repo.all(Blob) == []
    Repo.query!("SET LOCAL search_path TO #{prefix}")
    assert Repo.all(Blob) == []
    user = insert_avatar(nil)
    assert Honu.attached?(user.avatar)
    assert Ecto.get_meta(user.avatar.blob, :prefix) == nil
    assert Honu.read_blob(user.avatar.blob) == File.read(@image)
    assert Repo.aggregate(UserAttachment, :count, prefix: prefix) == 1
  end

  test "an insert claims staged files from different fields and returns the attached blobs", %{
    prefix: prefix
  } do
    params = %{"username" => "Taylor", "avatar" => %Plug.Upload{filename: "me.png", path: @image}}

    changeset =
      Ecto.put_meta(%User{}, prefix: prefix)
      |> User.changeset(params)
      |> cast_attachment(:avatar)
      |> put_attachment(:documents, [@image, @image])
      |> Honu.upload()

    blobs =
      for child <- [get_field(changeset, :avatar) | get_field(changeset, :documents)],
          do: child.blob

    refute Honu.attached?(blobs)
    assert {:ok, user} = Repo.insert(changeset)
    children = [user.avatar | user.documents]
    assert Enum.map(children, & &1.blob_id) == Enum.map(blobs, & &1.id)
    assert Enum.map(children, & &1.name) == ["avatar", "documents", "documents"]
    assert Repo.aggregate(Blob, :count, prefix: prefix) == 3

    for child <- children do
      assert child.record_id == user.id
      assert Honu.attached?(child)
      assert child.blob.attachment_type == "honu_user_attachments"
      assert is_nil(child.blob.expires_at)
      assert state(child.blob) == ["attached", "honu_user_attachments", nil]
      assert Honu.read_blob(child.blob) == File.read(@image)
    end
  end

  test "a pre-staged blob is claimed inside Repo.transact using the explicit write prefix", %{
    prefix: prefix
  } do
    blob = stage(prefix)
    changeset = User.changeset(%User{}, %{username: "Taylor"}) |> put_attachment(:avatar, blob)

    assert {:ok, user} = Repo.transact(fn -> Repo.insert(changeset, prefix: prefix) end)
    assert user.avatar.blob_id == blob.id
    assert user.avatar.blob.key == blob.key
    assert Honu.attached?(user.avatar)
    assert Repo.aggregate(Blob, :count, prefix: prefix) == 1
  end

  test "the child builder appends without preloading and returns the attached blob", %{
    prefix: prefix
  } do
    book = book_with_page(prefix)
    parent = Repo.get!(Book, book.id, prefix: prefix)
    refute Ecto.assoc_loaded?(parent.pages)
    blob = stage(prefix)
    changeset = Honu.build_attachment(parent, :pages, blob, page_number: 2)
    assert changeset.valid?
    assert {:ok, page} = Repo.insert(changeset)
    assert page.record_id == parent.id
    assert page.name == "pages"
    assert page.page_number == 2
    assert page.blob_id == blob.id
    assert Honu.attached?(page)
    assert Ecto.get_meta(page.blob, :prefix) == prefix
    assert state(blob) == ["attached", "honu_book_attachments", nil]

    assert Enum.map(Repo.preload(parent, :pages).pages, & &1.id) ==
             Enum.map(book.pages, & &1.id) ++ [page.id]

    assert Repo.aggregate(Blob, :count, prefix: prefix) == 2
    assert Disk.exists?(blob)
  end

  test "a failed child insert rolls back its claim and the same blob can be retried", %{
    prefix: prefix
  } do
    book = book_with_page(prefix)
    blob = stage(prefix)
    duplicate = Honu.build_attachment(book, :pages, blob, page_number: 1)
    assert {:error, rejected} = Repo.insert(duplicate)
    assert {"has already been taken", _} = rejected.errors[:record_id]
    assert_staged(blob)
    assert {:ok, page} = Repo.insert(Honu.build_attachment(book, :pages, blob, page_number: 2))
    assert Honu.attached?(page)
  end

  test "a later Multi failure restores the old attachment, its blob and the staged deadline", %{
    prefix: prefix
  } do
    user = insert_avatar(prefix)
    old = user.avatar
    replacement = change(user) |> put_attachment(:avatar, @image) |> Honu.upload()
    fresh = get_field(replacement, :avatar).blob

    multi =
      Multi.new()
      |> Multi.update(:user, replacement)
      |> Multi.run(:later, fn _, %{user: changed} ->
        assert Honu.attached?(changed.avatar)
        assert state(old.blob) == ["deleted", nil, nil]
        assert state(fresh) == ["attached", "honu_user_attachments", nil]
        {:error, :undo}
      end)

    assert {:error, :later, :undo, _} = Repo.transact(multi)
    assert state(old.blob) == ["attached", "honu_user_attachments", nil]
    assert_staged(fresh)
    assert Repo.get!(UserAttachment, old.id, prefix: prefix).blob_id == old.blob_id
    assert Disk.exists?(old.blob)
    assert {:ok, saved} = Repo.update(replacement)
    assert Honu.attached?(saved.avatar)
    assert saved.avatar.blob_id == fresh.id
    assert state(old.blob) == ["deleted", nil, nil]
    assert Disk.exists?(old.blob)
  end

  test "a metadata edit does not touch storage or reclaim the blob", %{prefix: prefix} do
    book = book_with_page(prefix)
    [page] = book.pages

    changeset =
      book
      |> change()
      |> put_attachment(:pages, [%{id: page.id, page_number: 7}])
      |> Honu.upload(service: :missing)

    assert {:ok, updated} = Repo.update(changeset)
    assert [saved] = updated.pages
    assert saved.id == page.id
    assert saved.page_number == 7
    assert saved.blob == page.blob
    assert Repo.aggregate(Blob, :count, prefix: prefix) == 1
    assert state(page.blob) == ["attached", "honu_book_attachments", nil]

    assert {:ok, %{pages: []}} = change(updated) |> put_attachment(:pages, []) |> Repo.update()
    assert state(page.blob) == ["deleted", nil, nil]
  end

  test "a collection edit claims only the new entry and marks only the removed one", %{
    prefix: prefix
  } do
    user =
      user(prefix)
      |> put_attachment(:documents, [@image, @image])
      |> Honu.upload()
      |> Repo.insert!()

    [old, keep] = user.documents

    changeset =
      change(user)
      |> put_attachment(:documents, [keep, %{id: old.id, file: @image}])
      |> Honu.upload()

    assert {:ok, updated} = Repo.update(changeset)
    assert [kept, new] = updated.documents
    assert kept.id == keep.id
    assert new.id != old.id
    assert Honu.attached?(new)
    assert state(keep.blob) == ["attached", "honu_user_attachments", nil]
    assert state(new.blob) == ["attached", "honu_user_attachments", nil]
    assert state(old.blob) == ["deleted", nil, nil]
    assert Repo.aggregate(UserAttachment, :count, prefix: prefix) == 2
  end

  test "a pending upload cannot be saved together with a staged blob", %{prefix: prefix} do
    blob = stage(prefix)
    changeset = user(prefix) |> put_attachment(:documents, [blob, @image])
    assert_raise ArgumentError, ~r/unstaged/, fn -> Repo.insert(changeset) end
    assert_staged(blob)
    assert Repo.aggregate(User, :count, prefix: prefix) == 0
  end

  test "the same blob cannot be claimed twice within one parent", %{prefix: prefix} do
    blob = stage(prefix)

    changeset =
      user(prefix) |> put_attachment(:avatar, blob) |> put_attachment(:documents, [blob])

    assert {:error, rejected} = Repo.insert(changeset)
    refute rejected.valid?
    assert Repo.aggregate(User, :count, prefix: prefix) == 0
    assert_staged(blob)
  end

  test "the claim checks the current state, key and deadline instead of trusting an old struct",
       %{prefix: prefix} do
    blob = stage(prefix)
    book = Repo.insert!(%Book{title: "Test"}, prefix: prefix)

    for invalid <- [%{blob | key: "wrong"}, Ecto.put_meta(blob, prefix: "other")] do
      assert {:error, rejected} =
               Repo.insert(Honu.build_attachment(book, :pages, invalid, page_number: 1))

      assert {_, [validation: :claim]} = rejected.errors[:blob]
      assert_staged(blob)
    end

    expire(blob)

    assert {:error, rejected} =
             Repo.insert(Honu.build_attachment(book, :pages, blob, page_number: 1))

    assert {_, [validation: :claim]} = rejected.errors[:blob]
    assert Repo.aggregate(BookAttachment, :count, prefix: prefix) == 0
    assert ["staged", nil, _] = state(blob)
  end

  test "a stale blob cannot be claimed across different attachment tables", %{prefix: prefix} do
    blob = stage(prefix)
    assert {:ok, _} = user(prefix) |> put_attachment(:avatar, blob) |> Repo.insert()
    changeset = book(prefix) |> put_attachment(:pages, [%{file: blob, page_number: 1}])
    assert {:error, rejected} = Repo.insert(changeset)
    refute rejected.valid?
    assert state(blob) == ["attached", "honu_user_attachments", nil]
    assert Repo.aggregate(Book, :count, prefix: prefix) == 0
  end

  test "a second repository cannot claim a blob even when it points at the same database", %{
    prefix: prefix
  } do
    blob = stage(prefix)
    other = start_supervised!({Repo, name: nil, pool_size: 1})
    original = Repo.put_dynamic_repo(other)

    try do
      assert {:error, rejected} = user(prefix) |> put_attachment(:avatar, blob) |> Repo.insert()
      assert {_, [validation: :claim]} = get_change(rejected, :avatar).errors[:blob]
    after
      Repo.put_dynamic_repo(original)
    end

    assert_staged(blob)
  end

  test "a skipped insert cannot commit a claim with no attachment", %{prefix: prefix} do
    book = book_with_page(prefix)
    blob = stage(prefix)
    duplicate = Honu.build_attachment(book, :pages, blob, page_number: 1)

    assert_raise ArgumentError, ~r/on_conflict/, fn ->
      Repo.insert(duplicate, on_conflict: :nothing)
    end

    assert_staged(blob)
  end

  test "a stale single attachment replacement reports a changeset conflict", %{prefix: prefix} do
    original = insert_avatar(prefix)
    stale = change(original) |> put_attachment(:avatar, @image) |> Honu.upload()
    candidate = get_field(stale, :avatar).blob

    latest =
      change(original) |> put_attachment(:avatar, @image) |> Honu.upload() |> Repo.update!()

    assert {:error, rejected} = Repo.update(stale)
    assert {"has already been replaced", _} = get_change(rejected, :avatar).errors[:blob]
    assert_staged(candidate)
    assert state(latest.avatar.blob) == ["attached", "honu_user_attachments", nil]

    assert Repo.get!(UserAttachment, latest.avatar.id, prefix: prefix).blob_id ==
             latest.avatar.blob_id
  end

  test "ordinary preloads, lookups and reloads include lifecycle fields", %{prefix: prefix} do
    user = insert_avatar(prefix)

    reloaded =
      Repo.get!(User, user.id, prefix: prefix) |> Repo.preload(avatar: :blob)

    assert Honu.attached?(reloaded.avatar)
    assert reloaded.avatar.blob.id == user.avatar.blob_id
    assert Ecto.get_meta(reloaded.avatar.blob, :prefix) == prefix
    assert reloaded.avatar.blob.attachment_type == "honu_user_attachments"
    assert Honu.attached?(Repo.get!(Blob, user.avatar.blob_id, prefix: prefix))

    staged = stage(prefix)
    saved = Repo.reload!(staged)
    assert saved.status == :staged
    assert saved.expires_at == staged.expires_at
    refute Honu.attached?(saved)
  end

  test "a waiting detach cannot delete an in-place replacement", %{prefix: prefix} do
    avatar = insert_avatar(prefix).avatar
    replacement = stage(prefix)

    replace = fn ->
      replacement
      |> change(status: :attached, attachment_type: "honu_user_attachments", expires_at: nil)
      |> Repo.update!()

      avatar |> change(blob_id: replacement.id) |> Repo.update!()
    end

    assert {:error, :stale} = compete(replace, fn -> Honu.detach(avatar) end, :commit)
    current = Repo.get!(UserAttachment, avatar.id, prefix: prefix)
    assert current.blob_id == replacement.id
    assert state(avatar.blob) == ["deleted", nil, nil]
    assert state(replacement) == ["attached", "honu_user_attachments", nil]

    assert {:ok, removed} = Honu.detach(current)
    assert Ecto.get_meta(removed, :prefix) == prefix
    assert state(replacement) == ["deleted", nil, nil]
    assert Disk.exists?(replacement)
  end

  test "only one of two concurrent claims commits, even across tables", %{prefix: prefix} do
    blob = stage(prefix)
    winner = user(prefix) |> put_attachment(:avatar, blob)
    other = book(prefix) |> put_attachment(:pages, [%{file: blob, page_number: 1}])

    assert {:error, rejected} =
             compete(fn -> Repo.insert!(winner) end, fn -> Repo.insert(other) end, :commit)

    [page] = get_change(rejected, :pages)
    assert {_, [validation: :claim]} = page.errors[:blob]
    assert state(blob) == ["attached", "honu_user_attachments", nil]
    assert Repo.aggregate(Book, :count, prefix: prefix) == 0
  end

  test "a waiting claim can finish after the first transaction rolls back", %{prefix: prefix} do
    first = stage(prefix)
    second = stage(prefix)
    first_changeset = user(prefix) |> put_attachment(:documents, [first, second])
    retry = user(prefix) |> put_attachment(:documents, [second, first])

    assert {:ok, saved} =
             compete(
               fn -> Repo.insert!(first_changeset) end,
               fn -> Repo.insert(retry) end,
               :rollback
             )

    assert Enum.map(saved.documents, & &1.blob_id) == [second.id, first.id]
    assert Enum.all?(saved.documents, &Honu.attached?/1)
    assert Repo.aggregate(User, :count, prefix: prefix) == 1
  end

  test "a waiting claim loses to a committed expiry", %{prefix: prefix} do
    blob = stage(prefix)
    changeset = user(prefix) |> put_attachment(:avatar, blob)

    assert {:error, rejected} =
             compete(
               fn ->
                 expire(blob)
                 assert {:ok, 1} = discard_expired(blob)
               end,
               fn -> Repo.insert(changeset) end,
               :commit
             )

    assert {_, [validation: :claim]} = get_change(rejected, :avatar).errors[:blob]
    assert state(blob) == ["deleted", nil, nil]
    assert Repo.aggregate(UserAttachment, :count, prefix: prefix) == 0
  end

  test "an expiry scan cannot discard a blob claimed while it waits", %{prefix: prefix} do
    blob = stage(prefix)
    changeset = user(prefix) |> put_attachment(:avatar, blob)

    assert {:ok, 0} =
             compete(fn -> Repo.insert!(changeset) end, fn -> discard_expired(blob) end, :commit)

    assert state(blob) == ["attached", "honu_user_attachments", nil]
  end

  defp discard_expired(blob) do
    prefix = Ecto.get_meta(blob, :prefix)

    result =
      Repo.query!(
        """
        UPDATE #{prefix}.honu_blobs
        SET status = 'deleted', deleted_at = timezone('UTC', now()), expires_at = NULL
        WHERE id = $1 AND status = 'staged' AND expires_at <= timezone('UTC', $2::timestamptz)
        """,
        [Ecto.UUID.dump!(blob.id), blob.expires_at]
      )

    {:ok, result.num_rows}
  end

  defp compete(first, second, outcome) do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)
    tag = if outcome == :commit, do: :ok, else: :error

    {^tag, task} =
      Repo.transact(fn ->
        first.()

        task =
          Task.Supervisor.async(supervisor, fn ->
            Sandbox.unboxed_run(Repo, fn ->
              Repo.transact(fn ->
                [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
                send(owner, {:contender, pid})
                second.()
              end)
            end)
          end)

        assert_receive {:contender, pid}, 2_000
        await_lock(pid, System.monotonic_time(:millisecond) + 2_000)
        {tag, task}
      end)

    Task.await(task)
  end

  defp await_lock(pid, deadline) do
    case Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid]).rows do
      [[true]] ->
        :ok

      [[false]] ->
        assert System.monotonic_time(:millisecond) < deadline,
               "second connection did not wait for the first"

        await_lock(pid, deadline)
    end
  end

  defp stage(prefix) do
    {:ok, blob} = Honu.upload_blob(@image, prefix: prefix)
    blob
  end

  defp user(prefix),
    do: User.changeset(Ecto.put_meta(%User{}, prefix: prefix), %{username: "Taylor"})

  defp book(prefix), do: Book.changeset(Ecto.put_meta(%Book{}, prefix: prefix), %{title: "Book"})

  defp book_with_page(prefix) do
    book(prefix)
    |> put_attachment(:pages, [%{file: @image, page_number: 1}])
    |> Honu.upload()
    |> Repo.insert!()
  end

  defp insert_avatar(prefix) do
    user(prefix) |> put_attachment(:avatar, @image) |> Honu.upload() |> Repo.insert!()
  end

  defp state(blob) do
    prefix = Ecto.get_meta(blob, :prefix)

    [row] =
      Repo.query!(
        "SELECT status, attachment_type, expires_at AT TIME ZONE 'UTC' FROM #{prefix}.honu_blobs WHERE id = $1",
        [Ecto.UUID.dump!(blob.id)]
      ).rows

    row
  end

  defp assert_staged(blob) do
    assert state(blob) == ["staged", nil, blob.expires_at]
    assert Disk.exists?(blob)
  end

  defp expire(blob) do
    prefix = Ecto.get_meta(blob, :prefix)

    Repo.query!(
      "UPDATE #{prefix}.honu_blobs SET expires_at = timezone('UTC', now()) - interval '1 minute' WHERE id = $1",
      [Ecto.UUID.dump!(blob.id)]
    )
  end
end
