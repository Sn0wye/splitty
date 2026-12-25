using Microsoft.EntityFrameworkCore;

namespace Splitty.Infrastructure;

public class ApplicationDbContext(DbContextOptions<ApplicationDbContext> options) : DbContext(options)
{
    public DbSet<Domain.Entities.User> User { get; set; }
    public DbSet<Domain.Entities.Group> Group { get; set; }
    public DbSet<Domain.Entities.GroupMembership> GroupMembership { get; set; }
    public DbSet<Domain.Entities.Expense> Expense { get; set; }
    public DbSet<Domain.Entities.ExpenseSplit> ExpenseSplit { get; set; }
    public DbSet<Domain.Entities.DeletedClientId> DeletedClientId { get; set; }
    public DbSet<Domain.Entities.RecurringExpense> RecurringExpense { get; set; }
    public DbSet<Domain.Entities.RecurringExpenseSplit> RecurringExpenseSplit { get; set; }
    public DbSet<Domain.Entities.Balance> Balance { get; set; }
    public DbSet<Domain.Entities.Invite> Invite { get; set; }
    public DbSet<Domain.Entities.OAuthAccount> OAuthAccount { get; set; }
    public DbSet<Domain.Entities.RefreshToken> RefreshToken { get; set; }

    public DbSet<Domain.Entities.SimplifiedDebt> SimplifiedDebt { get; set; }

    protected override void OnModelCreating(ModelBuilder modelBuilder)
    {
        modelBuilder.Entity<Domain.Entities.User>(entity =>
        {
            entity.HasKey(u => u.Id);
            entity.Property(u => u.Name).IsRequired().HasMaxLength(Domain.Entities.TextLimits.UserName);
            entity.Property(u => u.Email).IsRequired().HasMaxLength(255);
            // Tombstones all store an empty email, and a deleted user's address must be
            // free for a new sign-up. A deactivated user keeps theirs, so linking finds them.
            entity.HasIndex(u => u.Email).IsUnique().HasFilter("\"DeletedAt\" IS NULL");
            entity.Property(u => u.TokenVersion).IsRequired().HasDefaultValue(0);
            entity.Property(u => u.AvatarUrl).HasMaxLength(Domain.Entities.TextLimits.AvatarUrl);
            entity.Property(u => u.CreatedAt).IsRequired();
            entity.Property(u => u.UpdatedAt).IsRequired();
        });

        modelBuilder.Entity<Domain.Entities.OAuthAccount>(entity =>
        {
            entity.HasKey(a => a.Id);
            entity.Property(a => a.Provider).IsRequired();
            entity.Property(a => a.Subject).IsRequired().HasMaxLength(255);
            entity.Property(a => a.Email).IsRequired().HasMaxLength(255);
            entity.Property(a => a.CreatedAt).IsRequired();

            // The lookup every sign-in performs, and the guarantee that one provider
            // identity cannot be attached to two users.
            entity.HasIndex(a => new { a.Provider, a.Subject }).IsUnique();

            entity.HasOne(a => a.User)
                .WithMany()
                .HasForeignKey(a => a.UserId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        modelBuilder.Entity<Domain.Entities.RefreshToken>(entity =>
        {
            entity.HasKey(t => t.Id);
            entity.Property(t => t.TokenHash).IsRequired().HasMaxLength(64);
            entity.Property(t => t.CreatedAt).IsRequired();
            entity.Property(t => t.ExpiresAt).IsRequired();

            // The lookup every refresh and logout performs.
            entity.HasIndex(t => t.TokenHash).IsUnique();
            entity.HasIndex(t => t.FamilyId);

            entity.HasOne(t => t.User)
                .WithMany()
                .HasForeignKey(t => t.UserId)
                .OnDelete(DeleteBehavior.Cascade);

            // NO ACTION rather than RESTRICT: Postgres checks it at the end of the statement,
            // so the user cascade can delete a chain whose rows point at each other.
            entity.HasOne<Domain.Entities.RefreshToken>()
                .WithMany()
                .HasForeignKey(t => t.ReplacedById)
                .OnDelete(DeleteBehavior.NoAction);
        });

        modelBuilder.Entity<Domain.Entities.Group>(entity =>
        {
            entity.HasKey(g => g.Id);
            entity.Property(g => g.Name).IsRequired().HasMaxLength(Domain.Entities.TextLimits.GroupName);
            entity.Property(g => g.Description).HasMaxLength(Domain.Entities.TextLimits.GroupDescription);
            entity.Property(g => g.CreatedAt).IsRequired();
            entity.Property(g => g.CreatedBy).IsRequired();
            entity.Property(g => g.BalancesPending).IsRequired().HasDefaultValue(false);
            entity.Property(g => g.BalancesPendingGeneration).IsRequired().HasDefaultValue(0);

            // Text for the same reason as Expense.Category. The default backfills the groups
            // that predate the column, which displayed dollars. See
            // docs/adr/0007-a-group-has-one-currency.md.
            entity.Property(g => g.Currency)
                .IsRequired()
                .HasConversion<string>()
                .HasDefaultValue(Domain.Entities.Currency.USD);

            // Unique per creator, and only where a client sent one. The plain index stays for the
            // foreign key: a partial one cannot serve it. See docs/adr/0008-offline-writes.md.
            entity.HasIndex(g => g.CreatedBy);
            entity.HasIndex(g => new { g.CreatedBy, g.ClientId })
                .IsUnique()
                .HasFilter("\"ClientId\" IS NOT NULL");

            entity.HasOne(g => g.CreatedByUser)
                .WithMany()
                .HasForeignKey(g => g.CreatedBy)
                .OnDelete(DeleteBehavior.Restrict);

            entity.HasMany(g => g.Members)
                .WithOne(gm => gm.Group)
                .HasForeignKey(gm => gm.GroupId)
                .OnDelete(DeleteBehavior.Cascade);

            entity.HasMany(g => g.Balances)
                .WithOne(b => b.Group)
                .HasForeignKey(b => b.GroupId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        modelBuilder.Entity<Domain.Entities.GroupMembership>(entity =>
        {
            entity.HasKey(gm => gm.Id);
            entity.Property(gm => gm.JoinedAt).IsRequired();
            
            entity.HasIndex(gm => gm.GroupId);
            entity.HasIndex(gm => gm.UserId);
            entity.HasIndex(gm => new { gm.UserId, gm.GroupId }).IsUnique();

            entity.HasOne(gm => gm.User)
                .WithMany()
                .HasForeignKey(gm => gm.UserId)
                .OnDelete(DeleteBehavior.Cascade);

            entity.HasOne(gm => gm.Group)
                .WithMany(g => g.Members)
                .HasForeignKey(gm => gm.GroupId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        modelBuilder.Entity<Domain.Entities.Invite>(entity =>
        {
            entity.HasKey(i => i.Id);
            entity.Property(i => i.Code).IsRequired().HasMaxLength(6);
            entity.Property(i => i.CreatedAt).IsRequired();
            entity.Property(i => i.ExpiresAt).IsRequired();
            entity.Property(i => i.UsedCount).IsRequired().HasDefaultValue(0);

            entity.HasIndex(i => i.Code).IsUnique();

            entity.HasOne(i => i.Group)
                .WithMany()
                .HasForeignKey(i => i.GroupId)
                .OnDelete(DeleteBehavior.Cascade);

            entity.HasOne(i => i.CreatedByUser)
                .WithMany()
                .HasForeignKey(i => i.CreatedBy)
                .OnDelete(DeleteBehavior.Restrict);
        });

        modelBuilder.Entity<Domain.Entities.Expense>(entity =>
        {
            entity.HasKey(e => e.Id);
            entity.Property(e => e.Amount).IsRequired().HasColumnType("decimal(18,2)");
            entity.Property(e => e.Description).HasMaxLength(Domain.Entities.TextLimits.ExpenseDescription);
            entity.Property(e => e.Type).IsRequired().HasDefaultValue(Domain.Entities.ExpenseType.Expense);

            // Nullable so a settlement can store no mode; see Expense.SplitMode.
            entity.Property(e => e.SplitMode);

            // Text rather than the ordinal used by the two enum columns above it, because a
            // forty-four value list is edited and an ordinal punishes exactly those edits.
            // No check constraint: EF only ever writes member names, and the DTO
            // deserializer rejects an unknown token with a 400 before a handler runs. See
            // docs/adr/0002-expense-categories-are-a-closed-text-list.md.
            entity.Property(e => e.Category)
                .IsRequired()
                .HasConversion<string>()
                .HasDefaultValue(Domain.Entities.ExpenseCategory.General);
            entity.Property(e => e.CreatedAt).IsRequired();
            entity.Property(e => e.UpdatedAt).IsRequired();

            // Rows written before offline writes start at version 1 like any new row.
            entity.Property(e => e.Version).IsRequired().HasDefaultValue(1);

            // Unique per group, and only where a client sent one: rows written without a
            // client id share the absence. See docs/adr/0008-offline-writes.md.
            entity.HasIndex(e => new { e.GroupId, e.ClientId })
                .IsUnique()
                .HasFilter("\"ClientId\" IS NOT NULL");

            entity.HasOne(e => e.PaidByUser)
                .WithMany()
                .HasForeignKey(e => e.PaidBy)
                .OnDelete(DeleteBehavior.Restrict);

            entity.HasOne(e => e.Group)
                .WithMany()
                .HasForeignKey(e => e.GroupId)
                .OnDelete(DeleteBehavior.Cascade);

            // Deleting a recurring expense keeps what it added, as plain expenses.
            entity.HasOne(e => e.RecurringExpense)
                .WithMany()
                .HasForeignKey(e => e.RecurringExpenseId)
                .OnDelete(DeleteBehavior.SetNull);
        });

        modelBuilder.Entity<Domain.Entities.DeletedClientId>(entity =>
        {
            entity.HasKey(d => new { d.GroupId, d.ClientId });

            entity.HasOne<Domain.Entities.Group>()
                .WithMany()
                .HasForeignKey(d => d.GroupId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        modelBuilder.Entity<Domain.Entities.RecurringExpense>(entity =>
        {
            entity.HasKey(r => r.Id);
            entity.Property(r => r.Amount).IsRequired().HasColumnType("decimal(18,2)");
            entity.Property(r => r.Description).HasMaxLength(Domain.Entities.TextLimits.ExpenseDescription);
            entity.Property(r => r.SplitMode).IsRequired();
            // Text, like Expense.Category: see docs/adr/0002-expense-categories-are-a-closed-text-list.md.
            entity.Property(r => r.Category).IsRequired().HasConversion<string>();
            entity.Property(r => r.Frequency).IsRequired().HasConversion<string>();
            entity.Property(r => r.StartDate).IsRequired();
            entity.Property(r => r.TimeZone).IsRequired().HasMaxLength(Domain.Entities.TextLimits.TimeZone);
            // Together these tell a save that the recurring expense moved since it was read:
            // catch-up moves AddedThrough, and an edit may put it back but moves UpdatedAt.
            entity.Property(r => r.AddedThrough).IsRequired().IsConcurrencyToken();
            entity.Property(r => r.UpdatedAt).IsRequired().IsConcurrencyToken();
            entity.Property(r => r.CreatedAt).IsRequired();

            entity.HasIndex(r => r.GroupId);

            entity.HasOne(r => r.Group)
                .WithMany()
                .HasForeignKey(r => r.GroupId)
                .OnDelete(DeleteBehavior.Cascade);

            entity.HasOne<Domain.Entities.User>()
                .WithMany()
                .HasForeignKey(r => r.PaidBy)
                .OnDelete(DeleteBehavior.Restrict);
        });

        modelBuilder.Entity<Domain.Entities.RecurringExpenseSplit>(entity =>
        {
            entity.HasKey(s => s.Id);
            entity.Property(s => s.Amount).IsRequired().HasColumnType("decimal(18,2)");
            entity.Property(s => s.Percentage).HasColumnType("decimal(5,2)");

            entity.HasOne(s => s.RecurringExpense)
                .WithMany(r => r.Splits)
                .HasForeignKey(s => s.RecurringExpenseId)
                .OnDelete(DeleteBehavior.Cascade);

            entity.HasOne<Domain.Entities.User>()
                .WithMany()
                .HasForeignKey(s => s.UserId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        modelBuilder.Entity<Domain.Entities.ExpenseSplit>(entity =>
        {
            entity.HasKey(es => es.Id);
            entity.Property(es => es.Amount).IsRequired().HasColumnType("decimal(18,2)");
            entity.Property(es => es.Percentage).HasColumnType("decimal(5,2)");

            entity.HasOne(es => es.Expense)
                .WithMany(e => e.Splits)
                .HasForeignKey(es => es.ExpenseId)
                .OnDelete(DeleteBehavior.Cascade);

            entity.HasOne(es => es.User)
                .WithMany()
                .HasForeignKey(es => es.UserId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        modelBuilder.Entity<Domain.Entities.SimplifiedDebt>(entity =>
        {
            entity.HasKey(d => new { d.GroupId, d.FromUserId, d.ToUserId });
            entity.Property(d => d.Amount).HasColumnType("decimal(18,2)");
            entity.HasOne(d => d.FromUser).WithMany().HasForeignKey(d => d.FromUserId)
                .OnDelete(DeleteBehavior.Cascade);
            entity.HasOne(d => d.ToUser).WithMany().HasForeignKey(d => d.ToUserId)
                .OnDelete(DeleteBehavior.Cascade);
            entity.HasOne(d => d.Group).WithMany().HasForeignKey(d => d.GroupId)
                .OnDelete(DeleteBehavior.Cascade);
        });

        modelBuilder.Entity<Domain.Entities.Balance>(entity =>
        {
            entity.HasKey(b => b.Id);
            entity.Property(b => b.Amount).IsRequired().HasColumnType("decimal(18,2)");

            // The settle cap reads one row by this triple. Not unique: the replay is the
            // sole writer and uniqueness there is enforced by that, not by the schema.
            entity.HasIndex(b => new { b.GroupId, b.UserId, b.PeerId });

            entity.HasOne(b => b.User)
                .WithMany()
                .HasForeignKey(b => b.UserId)
                .OnDelete(DeleteBehavior.Cascade);

            entity.HasOne(b => b.Peer)
                .WithMany()
                .HasForeignKey(b => b.PeerId)
                .OnDelete(DeleteBehavior.Cascade);

            entity.HasOne(b => b.Group)
                .WithMany(g => g.Balances)
                .HasForeignKey(b => b.GroupId)
                .OnDelete(DeleteBehavior.Cascade);
        });
    }
}