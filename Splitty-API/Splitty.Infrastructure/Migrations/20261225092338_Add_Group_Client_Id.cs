using System;
using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace Splitty.Infrastructure.Migrations
{
    /// <inheritdoc />
    public partial class Add_Group_Client_Id : Migration
    {
        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.AddColumn<Guid>(
                name: "ClientId",
                table: "Group",
                type: "uuid",
                nullable: true);

            migrationBuilder.CreateIndex(
                name: "IX_Group_CreatedBy_ClientId",
                table: "Group",
                columns: new[] { "CreatedBy", "ClientId" },
                unique: true,
                filter: "\"ClientId\" IS NOT NULL");
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.DropIndex(
                name: "IX_Group_CreatedBy_ClientId",
                table: "Group");

            migrationBuilder.DropColumn(
                name: "ClientId",
                table: "Group");
        }
    }
}
